# Calibración de los σ de las mediciones del estimador (parte A de
# tesis-phd/.scratchpad/calibracion-pesos-cpd.md).
#
# El residuo r = z − h(x̂) no es el error de la medición: su varianza es
# Ω_ii = σ_i² − (H G⁻¹ Hᵀ)_ii < σ_i² (Abur & Expósito, sec. 5.3). Con σ correctos,
# media((r/σ)²) no vale 1, sino la redundancia local de cada clase de medición. Por eso cada
# clase se compara con su valor esperado E_t, que sale del caso sintético con ruido = σ:
#
#     σ_nuevo_t = σ_t · sqrt( media_real_t((r/σ)²) / E_t )
#
# - Clases: generación por tecnología (clave de pesos.json["generador"], o "default"),
#   intercambio y demanda_region. Las pseudo-mediciones no se calibran (parte C).
# - media_real_t: residuos de las horas de fechas_calibracion.csv (parte B), promediados con
#   el peso de su grupo (días que representa).
# - E_t: residuos del caso sintético misma_red (sin error de modelo) con ruido de nivel 1,
#   promediados sobre varias semillas. El nivel 0 se corre aparte para informar J₀.
# - Se excluyen las mediciones de generación con una unidad en pmin/pmax (`cota_activa`): su
#   residuo lo fija la cota, no el ruido. También las corridas que no convergen.
# - E_t depende de los σ (el ruido sintético se arma con ellos), así que se itera: cada
#   iteración corre todo con los pesos de la anterior. Corta cuando todos los factores quedan
#   a menos de `tol` de 1.
# - El factor multiplica `rel`/`rel_pmax` y `min_mw` de la clase, así que σ = f·σ exacto.
#   Se acota a [1/3, 3] por iteración, y vale 1 si la clase tiene menos de MUESTRAS_MINIMAS
#   residuos reales o sintéticos.
#
# Uso:
#   julia --project=<repo> test/calibracion/calibrar_pesos.jl <dir_zips> <salida> [iteraciones] [semillas] [trabajadores] [estadistico] [clases] [pesos_inicial] [tope_corredor]
# - <dir_zips>: carpeta con los PDyymmdd.zip de las fechas de calibración (no descarga nada).
# - iteraciones (3), semillas (10), trabajadores (6): procesos de Julia en paralelo, cada uno
#   con su caso de PSSE.
# - estadistico: "media" (por defecto, la regla del plan) o "mediana", que es robusta a los
#   corredores con residuo sistemático: compara la mediana de (r/σ)² real con la sintética.
# - clases: "general" (por defecto: generación por tecnología, intercambio y demanda_region) o
#   "corredores": un σ por corredor, en `intercambio.por_corredor`, y el resto de los σ fijos.
#   Así los corredores que el caso no reproduce pierden peso y los demás lo conservan. E_t se
#   calcula por corredor, así que conviene usar más semillas (20).
# - pesos_inicial: pesos de partida (por defecto src/config/pesos.json).
# - tope_corredor: σ máximo de un corredor, en veces el general de intercambio (por defecto
#   ACUMULADO_CORREDOR[2]). El piso queda en ACUMULADO_CORREDOR[1].
# - Los pesos se pasan a los trabajadores con la variable de entorno CPD_PESOS; no se toca
#   src/config/pesos.json.
# Escribe en <salida>/iterN/: pesos.json (los usados), calibracion.csv (por clase),
# escenarios.csv (por valle/resto/pico), mayores.csv (mediciones con más residuo) y una carpeta
# por corrida. En <salida>/: historia.csv y pesos_propuestos.json.
#
# Modo trabajador (lo lanza `calibrar`): ... calibrar_pesos.jl trabajador <dir_iter> <dir_zips> <tarea>...
# con tareas real_yyyy-mm-dd_HH o sint_r<nivel>_s<semilla>. Una tarea con mediciones.csv ya
# escrito se saltea, así que una iteración cortada se puede reanudar.

using CasosProgramacionDiaria, PowerModels, Ipopt, JuMP, DataFrames, CSV, JSON3, Dates, Test, Random, XLSX, Statistics

const _REPO = dirname(dirname(@__DIR__))
include(joinpath(_REPO, "test", "utils.jl"))
include(joinpath(_REPO, "test", "state_estimation", "utils.jl"))
include(joinpath(_REPO, "test", "sintetico", "pd_sintetica.jl"))
include(joinpath(_REPO, "test", "sintetico", "utils.jl"))

const PESOS_REPO = joinpath(_REPO, "src", "config", "pesos.json")
const FECHAS_CSV = joinpath(@__DIR__, "fechas_calibracion.csv")
const CASO_SINTETICO = joinpath(_REPO, "test", "sintetico", "inv25hr.sav")
const FECHA_SINTETICA = DateTime(2026, 2, 4, 14)   # hora de resto: get_base_case → inv26pi
const MUESTRAS_MINIMAS = 10
const FACTOR_MAXIMO = 3.0
const ACUMULADO_CORREDOR = (0.5, 2.0)    # σ de un corredor respecto del general de intercambio
const E_CORREDOR = (0.1, 1.0)             # cotas del valor esperado por corredor
const ESTADOS_OK = ("LOCALLY_SOLVED", "OPTIMAL", "ALMOST_LOCALLY_SOLVED")


# ---------------------------------------------------------------- tareas

nombre_real(fecha, hora) = "real_$(fecha)_$(lpad(hora, 2, '0'))"
nombre_sintetico(nivel, semilla) = "sint_r$(nivel)_s$(semilla)"

"Tareas de una iteración: las horas de calibración, el sintético sin ruido y con ruido 1 por semilla"
function tareas_calibracion(fechas::DataFrame, semillas)
    reales = [nombre_real(f.fecha, f.hora) for f in eachrow(fechas)]
    return vcat(reales, nombre_sintetico(0, 1), [nombre_sintetico(1, s) for s in semillas])
end


"""
    correr_tarea(tarea, dir_iter, dir_zips, cache)

Corre el estimador de una tarea y escribe en `<dir_iter>/<tarea>/` el log de Ipopt,
`estado.csv` y `mediciones.csv` (`measurement_report`). `cache` guarda la verdad y la red del
caso sintético entre tareas del mismo proceso.
"""
function correr_tarea(tarea, dir_iter, dir_zips, cache)
    dir = joinpath(dir_iter, tarea)
    isfile(joinpath(dir, "mediciones.csv")) && return
    mkpath(dir)
    log = joinpath(dir, "$(tarea)_se.log")
    estado, rep = try
        if startswith(tarea, "real_")
            fecha = DateTime(tarea[6:end], dateformat"yyyy-mm-dd_HH")
            prog = get_programacion_diaria(fecha; cache_dir=dir_zips)
            data = get_base_case(fecha)
            prepare_case!(data, prog)
            set_start_values!(data)
            res = run_state_estimation(data, ACPPowerModel, get_optimizer(; output_file=log))
            GC.gc()   # libera el log de Ipopt
            string(res["termination_status"]), measurement_report(data, res["solution"])
        else
            m = match(r"^sint_r([\d.]+)_s(\d+)$", tarea)
            m === nothing && error("tarea desconocida: $tarea")
            nivel, semilla = parse(Float64, m[1]), parse(Int, m[2])
            verdad, red = get!(cache, :sintetico) do
                v = cargar_verdad(CASO_SINTETICO, FECHA_SINTETICA)
                d = prepare_pm_case(CASO_SINTETICO, FECHA_SINTETICA)
                tomar_demanda!(d, get_base_case(FECHA_SINTETICA))   # variante misma_red
                (v, d)
            end
            _, adv = armar_pd_sintetica(verdad, FECHA_SINTETICA, joinpath(dir, "pd"); ruido=nivel, rng=Xoshiro(semilla))
            prog = get_programacion_diaria(FECHA_SINTETICA; cache_dir=joinpath(dir, "pd"))
            s = estimar_sintetico(deepcopy(red), prog, verdad, dir, tarea; advertencias=adv)
            s.resumen.estado, s.jm.mediciones
        end
    catch e
        @error "falló la tarea $tarea" exception = (e, catch_backtrace())
        "ERROR", DataFrame()
    end
    CSV.write(joinpath(dir, "estado.csv"), DataFrame(tarea=tarea, estado=estado, iter=iteraciones_ipopt(log)))
    CSV.write(joinpath(dir, "mediciones.csv"), rep)
    return
end


"""
    lanzar(tareas, dir_iter, dir_zips, archivo_pesos, n)

Reparte las tareas entre `n` procesos de Julia, con `CPD_PESOS = archivo_pesos`. Cada uno
corre en su carpeta `<dir_iter>/trabajador<i>/` (ahí queda su log) y abre un caso por vez.
"""
function lanzar(tareas, dir_iter, dir_zips, archivo_pesos, n)
    grupos = [tareas[i:n:end] for i in 1:min(n, length(tareas))]
    procesos = map(enumerate(grupos)) do (i, grupo)
        wdir = joinpath(dir_iter, "trabajador$i")
        mkpath(wdir)
        cmd = `$(Base.julia_cmd()) --project=$(_REPO) $(@__FILE__) trabajador $dir_iter $dir_zips $grupo`
        cmd = addenv(Cmd(cmd; dir=wdir), "CPD_PESOS" => archivo_pesos)
        run(pipeline(cmd; stdout=joinpath(wdir, "corrida.log"), stderr=joinpath(wdir, "corrida.log"), append=true); wait=false)
    end
    foreach(wait, procesos)
    return
end


# ---------------------------------------------------------------- estadísticas

"""
Clase de calibración de una medición, o `nothing` si no se calibra (pseudo-mediciones).
Con `clases = "corredores"`, cada intercambio es su propia clase (`intercambio:<nombre>`) y el
resto no se calibra.
"""
function clase_medicion(tipo, nombre, pesos, clases="general")
    if clases == "corredores"
        return tipo == "intercambio" ? "intercambio:" * nombre : nothing
    end
    if tipo == "generacion"
        t = CasosProgramacionDiaria._tecnologia(nombre)
        return "generacion_" * (haskey(pesos["generador"], t) ? t : "default")
    end
    return tipo in ("intercambio", "demanda_region") ? tipo : nothing
end


"""
    leer_residuos(dir_iter, fechas, pesos; clases="general")

Junta los `mediciones.csv` de las tareas que convergieron, con su clase, `r2 = (r/σ)²`, el
origen (`real`, `sint0` o `sint1`), el peso del grupo y el tipo de hora. Descarta las
pseudo-mediciones y las mediciones con cota activa. Devuelve `(residuos, estados)`.
"""
function leer_residuos(dir_iter, fechas, pesos; clases="general")
    info = Dict(nombre_real(f.fecha, f.hora) => (f.peso, f.tipo, f.escenario) for f in eachrow(fechas))
    estados = DataFrame()
    partes = DataFrame[]
    for tarea in sort(readdir(dir_iter))
        archivo = joinpath(dir_iter, tarea, "estado.csv")
        isfile(archivo) || continue
        e = CSV.read(archivo, DataFrame; stringtype=String, pool=false)
        append!(estados, e)
        e.estado[1] in ESTADOS_OK || continue
        df = CSV.read(joinpath(dir_iter, tarea, "mediciones.csv"), DataFrame; stringtype=String, pool=false)
        nrow(df) == 0 && continue
        df.clase = [clase_medicion(t, n, pesos, clases) for (t, n) in zip(df.tipo, df.nombre)]
        df = df[.!isnothing.(df.clase) .& ismissing.(df.cota_activa), :]
        df.clase = String.(df.clase)
        df.r2 = df.r_sigma .^ 2
        df.tarea .= tarea
        if startswith(tarea, "real_")
            peso, tipo_hora, escenario = info[tarea]
            df.origen .= "real"
            df.peso .= Float64(peso)
            df.tipo_hora .= tipo_hora
            df.escenario .= escenario
        else
            df.origen .= startswith(tarea, "sint_r0") ? "sint0" : "sint1"
            df.peso .= 1.0
            df.tipo_hora .= "sintetico"
            df.escenario .= 0
        end
        push!(partes, df[:, [:tarea, :origen, :peso, :tipo_hora, :escenario, :tipo, :clase, :nombre, :z_mw, :sigma_mw, :r_mw, :r2]])
    end
    return (isempty(partes) ? DataFrame() : reduce(vcat, partes), estados)
end


_media_ponderada(x, w) = isempty(x) ? NaN : sum(x .* w) / sum(w)
_mediana(x) = isempty(x) ? NaN : median(x)


"""
    estadisticas_clase(res; estadistico="media")

Por clase: cantidad de residuos, media y mediana de (r/σ)² reales (media ponderada por el
peso del grupo) y sintéticos, J₀ por medición del nivel 0, y el factor de σ.
"""
function estadisticas_clase(res; estadistico="media")
    filas = []
    for clase in sort(unique(res.clase))
        real = res[(res.clase .== clase) .& (res.origen .== "real"), :]
        s1 = res[(res.clase .== clase) .& (res.origen .== "sint1"), :]
        s0 = res[(res.clase .== clase) .& (res.origen .== "sint0"), :]
        media_real = _media_ponderada(real.r2, real.peso)
        j0 = isempty(s0.r2) ? NaN : mean(s0.r2)
        e_t = isempty(s1.r2) ? NaN : mean(s1.r2)
        if startswith(clase, "intercambio:") && isfinite(e_t)
            # por corredor: solo la parte del ruido (sin el residuo J₀ que la PD sintética no
            # reproduce), acotada a la redundancia posible y a un piso por el muestreo
            e_t = clamp(e_t - (isfinite(j0) ? j0 : 0.0), E_CORREDOR...)
        end
        mediana_real, mediana_sint = _mediana(real.r2), _mediana(s1.r2)
        cociente = estadistico == "media" ? media_real / e_t : mediana_real / mediana_sint
        suficiente = nrow(real) >= MUESTRAS_MINIMAS && nrow(s1) >= MUESTRAS_MINIMAS && isfinite(cociente) && cociente > 0
        factor = suficiente ? clamp(sqrt(cociente), 1 / FACTOR_MAXIMO, FACTOR_MAXIMO) : 1.0
        push!(filas, (
            clase = clase,
            n_real = nrow(real), n_sint = nrow(s1),
            media_real = media_real, e_t = e_t, j0_por_medicion = j0,
            mediana_real = mediana_real, mediana_sint = mediana_sint,
            factor_media = sqrt(media_real / e_t), factor_mediana = sqrt(mediana_real / mediana_sint),
            factor = factor, calibrada = suficiente,
            sigma_medio_mw = isempty(real.sigma_mw) ? NaN : mean(real.sigma_mw),
        ))
    end
    return DataFrame(filas)
end


"Media de (r/σ)² real por clase y tipo de hora, y su cociente con E_t"
function estadisticas_escenario(res, por_clase)
    e_t = Dict(zip(por_clase.clase, por_clase.e_t))
    real = res[res.origen .== "real", :]
    g = combine(groupby(real, [:clase, :tipo_hora]), nrow => :n, [:r2, :peso] => _media_ponderada => :media_real)
    g.cociente_e_t = g.media_real ./ [e_t[c] for c in g.clase]
    return sort!(g, [:clase, :tipo_hora])
end


"Mediciones reales con más residuo: media de (r/σ)² sobre las horas en que aparecen"
function mayores_residuos(res; n=40)
    real = res[res.origen .== "real", :]
    g = combine(groupby(real, [:clase, :nombre]), nrow => :horas, :r2 => mean => :media_r2,
        :r_mw => mean => :r_medio_mw, :sigma_mw => mean => :sigma_medio_mw)
    g.aporte = g.media_r2 .* g.horas
    sort!(g, :aporte, rev=true)
    return first(g, n)
end


# ---------------------------------------------------------------- pesos

"""
Claves de pesos.json que forman el σ de cada clase: `(bloque, clave de rel)`. Un corredor sin
entrada en `intercambio.por_corredor` la recibe con los valores generales.
"""
function _bloque(pesos, clase)
    startswith(clase, "generacion_") && return pesos["generador"][clase[12:end]], "rel_pmax"
    if startswith(clase, "intercambio:")
        p = pesos["intercambio"]
        por_corredor = get!(p, "por_corredor", Dict{String,Any}())
        return get!(por_corredor, clase[13:end], Dict{String,Any}("rel" => p["rel"], "min_mw" => p["min_mw"])), "rel"
    end
    return pesos[clase], "rel"
end


"""
Multiplica `rel` y `min_mw` de cada clase calibrada por su factor (copia de `pesos`). El σ de
cada corredor queda entre ACUMULADO_CORREDOR[1] y `tope_corredor` veces el general de `intercambio`.
"""
function aplicar_factores(pesos, por_clase; tope_corredor=ACUMULADO_CORREDOR[2])
    nuevos = deepcopy(pesos)
    for f in eachrow(por_clase)
        f.calibrada || continue
        bloque, rel = _bloque(nuevos, f.clase)
        factor = f.factor
        if startswith(f.clase, "intercambio:")
            acumulado = bloque[rel] / nuevos["intercambio"]["rel"]
            factor = clamp(acumulado * factor, ACUMULADO_CORREDOR[1], tope_corredor) / acumulado
        end
        bloque[rel] = round(bloque[rel] * factor; sigdigits=3)
        bloque["min_mw"] = round(bloque["min_mw"] * factor; sigdigits=3)
    end
    return nuevos
end


"`(rel, min_mw)` del σ de una clase"
_sigma_valores(pesos, clase) = (b = _bloque(pesos, clase); (Float64(b[1][b[2]]), Float64(b[1]["min_mw"])))


"σ de cada clase como `rel · min_mw` legible, para la historia"
_sigma_str(pesos, clase) = (b = _bloque(pesos, clase); "max($(b[1][b[2]]), $(b[1]["min_mw"]) MW)")


"Escribe un JSON con sangría, con las claves en el orden de `orden` (el archivo original)"
function _escribir_json(io, x, orden, nivel=0)
    sangria(n) = "    "^n
    if x isa AbstractDict
        claves = String[]
        orden isa AbstractDict && append!(claves, [String(k) for k in keys(orden) if haskey(x, String(k))])
        append!(claves, sort([k for k in keys(x) if !(k in claves)]))
        println(io, "{")
        for (i, k) in enumerate(claves)
            print(io, sangria(nivel + 1), JSON3.write(k), ": ")
            sub = orden isa AbstractDict ? get(orden, Symbol(k), nothing) : nothing
            _escribir_json(io, x[k], sub, nivel + 1)
            println(io, i < length(claves) ? "," : "")
        end
        print(io, sangria(nivel), "}")
    elseif x isa AbstractFloat
        print(io, repr(Float64(x)))   # 2.0 y no 2, como en el archivo original
    else
        print(io, JSON3.write(x))
    end
end

function escribir_pesos(archivo, pesos)
    orden = JSON3.read(read(PESOS_REPO, String))
    open(archivo, "w") do io
        _escribir_json(io, pesos, orden)
        println(io)
    end
end

leer_pesos(archivo) = JSON3.read(read(archivo, String), Dict{String,Any})


# ---------------------------------------------------------------- calibración

"""
    calibrar(dir_zips, salida; iteraciones=3, semillas=1:10, trabajadores=6, estadistico="media", clases="general", tol=0.05)

Itera la regla de calibración desde `src/config/pesos.json`. Devuelve
`(pesos, historia)` y escribe `<salida>/pesos_propuestos.json` y `<salida>/historia.csv`.
"""
function calibrar(dir_zips, salida; iteraciones=3, semillas=1:10, trabajadores=6,
                  estadistico="media", clases="general", tol=0.05, pesos_inicial=PESOS_REPO,
                  tope_corredor=ACUMULADO_CORREDOR[2])
    mkpath(salida)
    fechas = CSV.read(FECHAS_CSV, DataFrame; types=Dict(:fecha => String))
    tareas = tareas_calibracion(fechas, semillas)
    pesos = leer_pesos(pesos_inicial)
    historia = DataFrame()
    for it in 0:iteraciones-1
        dir = joinpath(salida, "iter$it")
        mkpath(dir)
        archivo = joinpath(dir, "pesos.json")
        isfile(archivo) ? (pesos = leer_pesos(archivo)) : escribir_pesos(archivo, pesos)
        t = @elapsed lanzar(tareas, dir, dir_zips, archivo, trabajadores)
        res, estados = leer_residuos(dir, fechas, pesos; clases)
        CSV.write(joinpath(dir, "estados.csv"), estados)
        fallidas = estados.tarea[.!in.(estados.estado, Ref(ESTADOS_OK))]
        isempty(fallidas) || @warn "iteración $it: tareas sin converger $fallidas"
        por_clase = estadisticas_clase(res; estadistico)
        CSV.write(joinpath(dir, "calibracion.csv"), por_clase)
        CSV.write(joinpath(dir, "escenarios.csv"), estadisticas_escenario(res, por_clase))
        CSV.write(joinpath(dir, "mayores.csv"), mayores_residuos(res))
        h = select(por_clase, :clase, :n_real, :media_real, :e_t, :factor)
        h.iteracion .= it
        h.sigma = [_sigma_str(pesos, c) for c in h.clase]
        h.j_real_por_medicion .= mean(res.r2[res.origen .== "real"])
        h.tareas_sin_converger .= length(fallidas)
        append!(historia, h)
        CSV.write(joinpath(salida, "historia.csv"), historia)
        @info "iteración $it ($(round(t / 60, digits=1)) min)" factores = Dict(zip(por_clase.clase, round.(por_clase.factor, digits=3)))
        nuevos = aplicar_factores(pesos, por_clase; tope_corredor)
        # no cuentan las clases que la cota acumulada de corredor no deja moverse (p. ej. los
        # que piden achicar más estando en el piso de 0,5×)
        libres = [f.calibrada && _sigma_valores(pesos, f.clase) != _sigma_valores(nuevos, f.clase) for f in eachrow(por_clase)]
        pesos = nuevos
        # con un σ por corredor, algunos factores siguen oscilando por el ruido de muestreo:
        # alcanza con que el 90 % quede dentro de tol
        desvios = abs.(por_clase.factor[libres] .- 1)
        criterio = clases == "corredores" ? (isempty(desvios) ? 0.0 : quantile(desvios, 0.9)) : maximum(desvios; init=0.0)
        @info "iteración $it: criterio de corte $(round(criterio, digits=3)) (tol $tol)"
        criterio < tol && break
    end
    commit = try readchomp(`git -C $(_REPO) rev-parse --short HEAD`) catch; "?" end
    pesos["_calibracion"] = "Calibrado el $(today()) con test/calibracion/calibrar_pesos.jl (commit $commit, " *
        "clases $clases" * (clases == "corredores" ? ", tope $(tope_corredor)× el general" : "") * ", estadístico $estadistico, $(maximum(historia.iteracion) + 1) iteraciones, $(length(semillas)) semillas): " *
        "σ_t · sqrt(media_real((r/σ)²) / E_t) por clase, con las horas de test/calibracion/fechas_calibracion.csv " *
        "y E_t del caso sintético misma_red con ruido = σ. Pseudo-mediciones sin calibrar."
    escribir_pesos(joinpath(salida, "pesos_propuestos.json"), pesos)
    return (; pesos, historia)
end


if abspath(PROGRAM_FILE) == abspath(@__FILE__)
    if ARGS[1] == "trabajador"
        dir_iter, dir_zips = ARGS[2], ARGS[3]
        cache = Dict{Symbol,Any}()
        for tarea in ARGS[4:end]
            @info "tarea $tarea" CPD_PESOS = get(ENV, "CPD_PESOS", "")
            correr_tarea(tarea, dir_iter, dir_zips, cache)
        end
    else
        dir_zips, salida = ARGS[1], ARGS[2]
        entero(i, d) = length(ARGS) >= i ? parse(Int, ARGS[i]) : d
        iteraciones, n_semillas, trabajadores = entero(3, 3), entero(4, 10), entero(5, 6)
        estadistico = length(ARGS) >= 6 ? ARGS[6] : "media"
        estadistico in ("media", "mediana") || error("estadístico desconocido: $estadistico")
        clases = length(ARGS) >= 7 ? ARGS[7] : "general"
        clases in ("general", "corredores") || error("clases desconocidas: $clases")
        pesos_inicial = length(ARGS) >= 8 ? ARGS[8] : PESOS_REPO
        tope_corredor = length(ARGS) >= 9 ? parse(Float64, ARGS[9]) : ACUMULADO_CORREDOR[2]
        r = calibrar(dir_zips, salida; iteraciones, semillas=1:n_semillas, trabajadores, estadistico, clases, pesos_inicial, tope_corredor)
        show(stdout, r.historia; allrows=true, allcols=true); println()
    end
end
