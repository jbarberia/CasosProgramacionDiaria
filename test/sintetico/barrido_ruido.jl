# Barrido de ruido del caso sintético inv25hr.
#
# Repite la estimación con ruido ruido·σ·ε (ε ~ N(0,1), σ de pesos.json) en los valores de la
# PD sintética y verifica que el estimador se comporte como un WLS:
#   - converge en todas las corridas;
#   - el error de las demandas regionales y de los corredores crece con el ruido;
#   - el estimador filtra el ruido: el error de los corredores (en σ) queda por debajo del
#     ruido de la medición;
#   - J de las mediciones reales crece con ruido²: (J − J₀) / (m · ruido²) ≈ (m − n)/m, la
#     fracción de redundancia, estable entre niveles (≈ 0,45 en test-16; Abur & Expósito, cap. 5).
#
# Formas de correrlo:
#   - desde runtests.jl (después de sintetico/pd_sintetica.jl y sintetico/utils.jl);
#   - suelto, un proceso por nivel para ir más rápido:
#       julia --project=<repo> test/sintetico/barrido_ruido.jl <salida> <variante> <niveles> <semillas>
#     p. ej. `... barrido_ruido.jl C:/tmp/barrido misma_red 0,1,2 1,2`. Los tests entre niveles
#     solo corren si hay más de un nivel.
#
# Variables globales opcionales (al incluirlo desde runtests): SALIDA_SINTETICO,
# BARRIDO_VARIANTE ("misma_red" o "red_propia"), BARRIDO_NIVELES, BARRIDO_SEMILLAS.

const _BARRIDO_SUELTO = abspath(PROGRAM_FILE) == abspath(@__FILE__)

if _BARRIDO_SUELTO
    using CasosProgramacionDiaria, PowerModels, Ipopt, JuMP, DataFrames, CSV, JSON3, Dates, Test, Random, XLSX
    include(joinpath(dirname(@__DIR__), "utils.jl"))
    include(joinpath(dirname(@__DIR__), "state_estimation", "utils.jl"))
    include(joinpath(@__DIR__, "pd_sintetica.jl"))
    include(joinpath(@__DIR__, "utils.jl"))
end

caso_barrido = joinpath(@__DIR__, "inv25hr.sav")
fecha_barrido = DateTime(2026, 2, 4, 14)   # hora de resto: get_base_case → inv26pi

if _BARRIDO_SUELTO
    salida_barrido = ARGS[1]
    variante_barrido = ARGS[2]
    niveles_barrido = parse.(Float64, split(ARGS[3], ","))
    semillas_barrido = parse.(Int, split(ARGS[4], ","))
else
    salida_barrido = joinpath(
        isdefined(Main, :SALIDA_SINTETICO) ? Main.SALIDA_SINTETICO : joinpath(dirname(@__DIR__), "output", "sintetico"),
        "barrido")
    variante_barrido = isdefined(Main, :BARRIDO_VARIANTE) ? Main.BARRIDO_VARIANTE : "misma_red"
    niveles_barrido = isdefined(Main, :BARRIDO_NIVELES) ? Main.BARRIDO_NIVELES : [0.0, 1.0, 2.0]
    semillas_barrido = isdefined(Main, :BARRIDO_SEMILLAS) ? Main.BARRIDO_SEMILLAS : [1, 2]
end
variante_barrido in ("misma_red", "red_propia") || error("variante desconocida: $variante_barrido")
mkpath(salida_barrido)


"""
    correr_barrido(salida, variante, niveles, semillas)

Una estimación por nivel y semilla (con ruido 0 alcanza una sola semilla). Cada corrida
escribe su PD, su log y su xlsx en `<salida>/<variante>_r<nivel>_s<semilla>/`. Devuelve un
DataFrame con el resumen de `estimar_sintetico`, que también queda en
`<salida>/barrido_<variante>.csv`.
"""
function correr_barrido(salida, variante, niveles, semillas)
    data_verdad = cargar_verdad(caso_barrido, fecha_barrido)
    data_base = get_base_case(fecha_barrido)
    data_red = if variante == "misma_red"
        d = prepare_pm_case(caso_barrido, fecha_barrido)
        tomar_demanda!(d, data_base)
        d
    else
        data_base
    end

    filas = []
    for nivel in niveles, semilla in (nivel == 0 ? semillas[1:1] : semillas)
        nombre = "$(variante)_r$(nivel)_s$(semilla)"
        dir = joinpath(salida, nombre)
        mkpath(dir)
        _, adv = armar_pd_sintetica(data_verdad, fecha_barrido, joinpath(dir, "pd"); ruido=nivel, rng=Xoshiro(semilla))
        prog = get_programacion_diaria(fecha_barrido; cache_dir=joinpath(dir, "pd"))
        s = estimar_sintetico(deepcopy(data_red), prog, data_verdad, dir, nombre; advertencias=adv)
        push!(filas, merge((variante=variante, nivel=nivel, semilla=semilla), s.resumen))
        CSV.write(joinpath(salida, "barrido_$(variante).csv"), DataFrame(filas))
    end
    return DataFrame(filas)
end


"Medias por nivel de ruido de las métricas del barrido"
function resumir_barrido(df)
    media(x) = sum(x) / length(x)
    g = combine(groupby(df, :nivel),
        nrow => :corridas,
        [:j_real, :m_real] => ((j, m) -> media(j ./ m)) => :j_sobre_m,
        :rms_dva => media => :rms_dva,
        :rms_corredor_mw => media => :rms_corredor_mw,
        :rms_corredor_sigma => media => :rms_corredor_sigma,
        :rms_region_mw => media => :rms_region_mw,
        :max_region_sigma => maximum => :max_region_sigma,
        :recuperado => media => :recuperado)
    sort!(g, :nivel)
    # redundancia efectiva: (J/m − J₀/m) / ruido², con J₀ el del nivel 0 si se corrió
    j0 = any(==(0), g.nivel) ? g.j_sobre_m[findfirst(==(0), g.nivel)] : 0.0
    g.redundancia = [n > 0 ? (j - j0) / n^2 : NaN for (n, j) in zip(g.nivel, g.j_sobre_m)]
    return g
end


df_barrido = correr_barrido(salida_barrido, variante_barrido, niveles_barrido, semillas_barrido)
resumen_barrido = resumir_barrido(df_barrido)
CSV.write(joinpath(salida_barrido, "resumen_$(variante_barrido).csv"), resumen_barrido)
show(stdout, MIME"text/plain"(), resumen_barrido; allcols=true); println()

# Tolerancias fijadas con los barridos de test-16 y test-20 (scratchpad/), variante misma_red.
@testset "barrido de ruido $variante_barrido" begin
    @testset "convergencia" begin
        for r in eachrow(df_barrido)
            @test r.estado in ("LOCALLY_SOLVED", "OPTIMAL")
        end
    end

    con_ruido = filter(:nivel => >(0), resumen_barrido)
    @testset "filtrado del ruido" begin
        # el estimador queda más cerca de la verdad que las mediciones de los corredores
        for r in eachrow(filter(:nivel => >=(1), con_ruido))
            @test r.rms_corredor_sigma < r.nivel
        end
    end

    @testset "J crece con ruido²" begin
        # redundancia efectiva (m − n)/m ≈ 0,45: entre 0,25 y 0,7, y estable entre niveles
        for r in eachrow(con_ruido)
            @test 0.25 <= r.redundancia <= 0.7
        end
        if nrow(con_ruido) > 1
            @test maximum(con_ruido.redundancia) - minimum(con_ruido.redundancia) <= 0.2
        end
    end

    if nrow(resumen_barrido) > 1
        @testset "el error crece con el ruido" begin
            @test issorted(resumen_barrido.rms_region_mw)
            @test issorted(resumen_barrido.rms_corredor_mw)
            @test issorted(resumen_barrido.j_sobre_m)
        end
    end
end
