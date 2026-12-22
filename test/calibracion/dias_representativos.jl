# Días representativos de la programación diaria, para calibrar los pesos del estimador.
#
# Agrupa los días de la PD por su estado operativo y elige un día real por grupo (el más
# cercano al centroide), con tres horas: valle, resto y pico. Pasos:
#   1. variables por hora en tres bloques, que reflejan lo que mide el estimador:
#      - demanda neta por región (BALANCE);
#      - generación por región y tipo (VALORES_GENERADORES) e hidro > 50 MW y bombeo por región (BALANCE);
#      - corredores de intercambios.json (mismo armado que map_flows_to_case!) e
#        importación/exportación por Salto Grande;
#   2. vector diario con las 24 horas de cada variable, estandarizado por variable; cada
#      bloque se divide por √(n.º de variables), para que los tres pesen igual;
#   3. PCA hasta el 95 % de la varianza y k-means (k-means++, varias corridas);
#   4. métricas para K = 2…15: varianza explicada, silueta, y error en MW de reemplazar cada día
#      por el representante de su grupo. K por defecto: el codo de la varianza explicada;
#   5. representante de cada grupo: el día más cercano al centroide fuera de MESES_EXCLUIDOS
#      (junio de 2025, mes de validación de la tesis). Esos días sí entran al clustering.
#
# Uso suelto:
#   julia --project=<repo> test/calibracion/dias_representativos.jl <dir_zips> <salida> [K]
# <dir_zips> tiene los PDyymmdd.zip (no descarga nada). Sin K, lo elige `elegir_k`.
# Escribe en <salida>: metricas_k.csv, clusters.csv, perfiles.csv, extremos.csv y
# fechas_calibracion.csv. Este último se copia a mano a test/calibracion/ para versionarlo.

using CasosProgramacionDiaria, DataFrames, CSV, Dates, Statistics, LinearAlgebra, Random
using Clustering

const _CPD = CasosProgramacionDiaria
const HORAS_DIA = ["H" * lpad(h, 2, '0') for h in 1:24]   # H01 = hora 0 (pd_hour_str)
const MESES_EXCLUIDOS = [(2025, 6)]
const HORAS_VALLE = 0:6                                    # horas del caso de valle (get_base_case)
const HORAS_RESTO = 7:18                                   # horas candidatas a "resto"
const PRESENCIA_MINIMA = 0.95                              # fracción de días en que debe estar una variable
const TABLAS_PD = ["BALANCE", "VALORES_GENERADORES", "INTERCONEXIONES"]


"Fecha de un `PDyymmdd.zip`, o `nothing` si el nombre no tiene ese formato"
function fecha_zip(archivo)
    m = match(r"^PD(\d{6})\.zip$", basename(archivo))
    m === nothing && return nothing
    return Date(m[1], dateformat"yymmdd") + Year(2000)
end


"Valores de las 24 horas de una fila de la PD (NaN donde falta el dato)"
_horas(fila) = Float64[coalesce(fila[h], NaN) for h in HORAS_DIA]


"""
    variables_dia(prog, intercambios)

Variables de un día de la PD, cada una con sus 24 horas (MW): un `Dict` bloque → (nombre →
vector). Devuelve `nothing` si al día le falta una tabla.
"""
function variables_dia(prog, intercambios)
    all(t -> haskey(prog, t), TABLAS_PD) || return nothing
    bloques = Dict(b => Dict{String,Vector{Float64}}() for b in ("demanda", "generacion", "corredores"))
    sumar!(d, k, v) = (d[k] = get(d, k, zeros(24)) .+ v)

    for fila in eachrow(prog["BALANCE"])
        variable = uppercase(string(fila.VARIABLE))
        rge = string(fila.RGE)
        if variable == "DEMANDA NETA"
            sumar!(bloques["demanda"], rge, _horas(fila))
        elseif variable in ("REN HIDRO >50MW", "BOMBEO")
            sumar!(bloques["generacion"], "$rge $variable", _horas(fila))
        elseif variable in ("IMPORTACION", "EXPORTACION")
            sumar!(bloques["corredores"], "$rge $variable", _horas(fila))
        end
    end

    for fila in eachrow(prog["VALORES_GENERADORES"])
        sumar!(bloques["generacion"], "$(fila.REGION) $(fila.TIPO)", _horas(fila))
    end

    tabla = _CPD._tabla_interconexiones(prog, HORAS_DIA)
    for (nombre, corredor) in intercambios
        flujo = _CPD._flujo_programado(tabla, prog, corredor, HORAS_DIA)
        flujo === nothing || (bloques["corredores"][nombre] = flujo)
    end
    return bloques
end


"""
    leer_pd(dir; fechas=nothing)

Lee los `PDyymmdd.zip` de `dir` y arma la matriz de variables. Devuelve un NamedTuple con
`fechas`, `nombres` (bloque, variable), `datos` (días × variables × 24 horas, MW) y
`descartados` (fechas sin alguna tabla o con datos faltantes). Una variable entra si está
en al menos `PRESENCIA_MINIMA` de los días; en generación, la ausencia de un grupo es 0.
"""
function leer_pd(dir; fechas=nothing)
    intercambios = _CPD.get_configuration_data()["intercambios"]
    archivos = sort([f for f in readdir(dir; join=true) if fecha_zip(f) !== nothing], by=fecha_zip)
    fechas === nothing || (archivos = [f for f in archivos if fecha_zip(f) in fechas])

    por_dia = Pair{Date,Any}[]
    descartados = Date[]
    for archivo in archivos
        f = fecha_zip(archivo)
        v = variables_dia(_CPD.parse_programacion(archivo; tablas=TABLAS_PD), intercambios)
        v === nothing ? push!(descartados, f) : push!(por_dia, f => v)
    end

    # variables presentes en casi todos los días
    nombres = Tuple{String,String}[]
    for bloque in ("demanda", "generacion", "corredores")
        cuenta = Dict{String,Int}()
        for (_, v) in por_dia, k in keys(v[bloque])
            cuenta[k] = get(cuenta, k, 0) + 1
        end
        minimo = bloque == "generacion" ? 1 : ceil(Int, PRESENCIA_MINIMA * length(por_dia))
        append!(nombres, [(bloque, k) for k in sort(collect(keys(cuenta))) if cuenta[k] >= minimo])
    end

    datos = fill(NaN, length(por_dia), length(nombres), 24)
    for (i, (_, v)) in enumerate(por_dia), (j, (bloque, k)) in enumerate(nombres)
        valor = get(v[bloque], k, nothing)
        if valor !== nothing
            datos[i, j, :] = valor
        elseif bloque == "generacion"
            datos[i, j, :] .= 0.0
        end
    end

    completos = [all(isfinite, datos[i, :, :]) for i in axes(datos, 1)]
    append!(descartados, first.(por_dia[.!completos]))
    return (fechas=first.(por_dia[completos]), nombres=nombres,
            datos=datos[completos, :, :], descartados=sort(descartados))
end


"""
    espacio_diario(datos, nombres; varianza=0.95)

Vector diario estandarizado por variable (sobre todos los días y horas), con cada bloque
dividido por √(n.º de variables), proyectado en las componentes principales que explican
`varianza`. Las variables constantes no entran.
"""
function espacio_diario(datos, nombres; varianza=0.95)
    dias, nvar, _ = size(datos)
    μ = [mean(datos[:, j, :]) for j in 1:nvar]
    σ = [std(vec(datos[:, j, :])) for j in 1:nvar]
    activas = findall(>(1e-6), σ)
    tamano = Dict(b => count(j -> nombres[j][1] == b, activas) for b in unique(first.(nombres)))

    X = zeros(dias, length(activas) * 24)
    for (c, j) in enumerate(activas)
        escala = σ[j] * sqrt(tamano[nombres[j][1]])
        X[:, (c - 1) * 24 + 1:c * 24] = (datos[:, j, :] .- μ[j]) ./ escala
    end
    X .-= mean(X, dims=1)

    F = svd(X)
    explicada = cumsum(F.S .^ 2) ./ sum(F.S .^ 2)
    ncomp = findfirst(>=(varianza), explicada)
    return F.U[:, 1:ncomp] .* F.S[1:ncomp]'
end


"k-means con k-means++ y `corridas` arranques; devuelve el de menor costo"
function agrupar(Z, k; corridas=20, semilla=1234)
    rng = Xoshiro(semilla)
    mejor = nothing
    for _ in 1:corridas
        r = kmeans(permutedims(Z), k; init=:kmpp, rng=rng, maxiter=500)
        (mejor === nothing || r.totalcost < mejor.totalcost) && (mejor = r)
    end
    return mejor
end


"Días que pueden representar a su grupo: fuera de los meses de `MESES_EXCLUIDOS`"
elegible(f::Date) = (year(f), month(f)) ∉ MESES_EXCLUIDOS


"""
Representante de cada grupo: el día elegible más cercano al centroide. Si un grupo no tiene
días elegibles, queda `nothing`.
"""
function representantes(Z, r, fechas)
    k = size(r.centers, 2)
    rep = Vector{Union{Int,Nothing}}(nothing, k)
    for c in 1:k
        dias = [i for i in findall(==(c), assignments(r)) if elegible(fechas[i])]
        isempty(dias) && continue
        dist = [norm(Z[i, :] .- r.centers[:, c]) for i in dias]
        rep[c] = dias[argmin(dist)]
    end
    return rep
end


"Demanda SADI horaria (MW): suma de la demanda neta de las regiones"
demanda_sadi(datos, nombres) = dropdims(sum(datos[:, findall(n -> n[1] == "demanda", nombres), :], dims=2), dims=2)


"""
    metricas_k(Z, datos, nombres, fechas; ks=2:15)

Por K: varianza explicada (1 − WCSS/TSS), silueta media, y RMSE (MW) de la demanda SADI
y de los corredores al reemplazar cada día por el representante de su grupo.
"""
function metricas_k(Z, datos, nombres, fechas; ks=2:15)
    tss = sum(abs2, Z .- mean(Z, dims=1))
    D = [norm(Z[i, :] .- Z[j, :]) for i in axes(Z, 1), j in axes(Z, 1)]
    sadi = demanda_sadi(datos, nombres)
    corredores = findall(n -> n[1] == "corredores", nombres)

    filas = []
    for k in ks
        r = agrupar(Z, k)
        rep = representantes(Z, r, fechas)
        a = assignments(r)
        dias = [i for i in eachindex(a) if rep[a[i]] !== nothing]
        par = [(i, rep[a[i]]) for i in dias]
        rmse_sadi = sqrt(mean(abs2, reduce(vcat, [sadi[i, :] .- sadi[j, :] for (i, j) in par])))
        rmse_corr = sqrt(mean(abs2, reduce(vcat, [vec(datos[i, corredores, :] .- datos[j, corredores, :]) for (i, j) in par])))
        push!(filas, (k=k, explicada=1 - r.totalcost / tss, silueta=mean(silhouettes(a, D)),
                      rmse_sadi_mw=rmse_sadi, rmse_corredores_mw=rmse_corr,
                      menor_grupo=minimum(counts(r)), sin_representante=count(isnothing, rep)))
    end
    return DataFrame(filas)
end


"""
K por defecto (codo): el menor K tal que sumar un grupo aumenta la varianza explicada menos
de `mejora`. Si ninguno cumple, el mayor K evaluado. `metricas` debe tener K consecutivos.
"""
function elegir_k(metricas; mejora=0.02)
    for i in 1:nrow(metricas) - 1
        if metricas.explicada[i + 1] - metricas.explicada[i] < mejora
            return metricas.k[i]
        end
    end
    return metricas.k[end]
end


"""
Horas de calibración de un día a partir de su demanda SADI horaria (índice 1 = hora 0):
valle = mínimo en `HORAS_VALLE`, pico = máximo del día, resto = hora de `HORAS_RESTO` con la
demanda más cercana a la media del día (distinta del pico).
"""
function horas_calibracion(sadi_dia)
    horas = 0:23
    valle = HORAS_VALLE[argmin(sadi_dia[HORAS_VALLE .+ 1])]
    pico = horas[argmax(sadi_dia)]
    candidatas = [h for h in HORAS_RESTO if h != pico]
    resto = candidatas[argmin(abs.(sadi_dia[candidatas .+ 1] .- mean(sadi_dia)))]
    return [("valle", valle), ("resto", resto), ("pico", pico)]
end


"""
    seleccionar_dias(dir; k=nothing, salida=nothing, fechas=nothing, ks=2:15)

Pipeline completo. Devuelve un NamedTuple con las tablas; si se da `salida`, las escribe ahí
como CSV. Los grupos se numeran por demanda SADI media creciente.
"""
function seleccionar_dias(dir; k=nothing, salida=nothing, fechas=nothing, ks=2:15)
    pd = leer_pd(dir; fechas)
    Z = espacio_diario(pd.datos, pd.nombres)
    ks = filter(<(length(pd.fechas)), ks)
    metricas = metricas_k(Z, pd.datos, pd.nombres, pd.fechas; ks)
    k = something(k, elegir_k(metricas))

    r = agrupar(Z, k)
    sadi = demanda_sadi(pd.datos, pd.nombres)
    a = assignments(r)
    orden = sortperm([mean(sadi[a .== c, :]) for c in 1:k])   # orden[n] = grupo original del grupo n
    nuevo = invperm(orden)
    a = nuevo[a]
    rep = representantes(Z, r, pd.fechas)[orden]
    distancia = [norm(Z[i, :] .- r.centers[:, orden[a[i]]]) for i in eachindex(a)]

    clusters = DataFrame(fecha=pd.fechas, cluster=a, distancia=distancia,
                         dia_semana=dayname.(pd.fechas), mes=month.(pd.fechas),
                         elegible=elegible.(pd.fechas), representante=[i in rep for i in eachindex(a)])

    fechas_cal = DataFrame(escenario=Int[], peso=Int[], fecha=Date[], hora=Int[], tipo=String[], demanda_sadi_mw=Float64[])
    for c in 1:k
        rep[c] === nothing && continue
        for (tipo, h) in horas_calibracion(sadi[rep[c], :])
            push!(fechas_cal, (c, count(==(c), a), pd.fechas[rep[c]], h, tipo, sadi[rep[c], h + 1]))
        end
    end

    # perfiles por grupo: media y representante de la demanda por región y de la SADI
    perfiles = DataFrame(cluster=Int[], variable=String[], hora=Int[], media_mw=Float64[], representante_mw=Float64[])
    demanda = [(n[2], j) for (j, n) in enumerate(pd.nombres) if n[1] == "demanda"]
    for c in 1:k
        dias = findall(==(c), a)
        for h in 0:23
            push!(perfiles, (c, "SADI", h, mean(sadi[dias, h + 1]), rep[c] === nothing ? NaN : sadi[rep[c], h + 1]))
            for (nombre, j) in demanda
                push!(perfiles, (c, nombre, h, mean(pd.datos[dias, j, h + 1]),
                                 rep[c] === nothing ? NaN : pd.datos[rep[c], j, h + 1]))
            end
        end
    end

    extremos = first(sort(clusters, :distancia, rev=true), 10)

    if salida !== nothing
        mkpath(salida)
        CSV.write(joinpath(salida, "metricas_k.csv"), metricas)
        CSV.write(joinpath(salida, "clusters.csv"), clusters)
        CSV.write(joinpath(salida, "perfiles.csv"), perfiles)
        CSV.write(joinpath(salida, "extremos.csv"), extremos)
        CSV.write(joinpath(salida, "fechas_calibracion.csv"), fechas_cal)
    end
    return (k=k, metricas=metricas, clusters=clusters, fechas_calibracion=fechas_cal,
            perfiles=perfiles, extremos=extremos, descartados=pd.descartados,
            nombres=pd.nombres, componentes=size(Z, 2))
end


if abspath(PROGRAM_FILE) == abspath(@__FILE__)
    dir, salida = ARGS[1], ARGS[2]
    k = length(ARGS) >= 3 ? parse(Int, ARGS[3]) : nothing
    t = @elapsed res = seleccionar_dias(dir; k, salida)
    println("días: $(nrow(res.clusters)), descartados: $(length(res.descartados)) $(res.descartados)")
    println("variables por bloque: ", Dict(b => count(n -> n[1] == b, res.nombres) for b in unique(first.(res.nombres))),
            ", componentes principales: $(res.componentes)")
    show(stdout, res.metricas; allrows=true); println()
    println("K = $(res.k)")
    show(stdout, combine(groupby(res.clusters, :cluster), nrow => :dias); allrows=true); println()
    show(stdout, res.fechas_calibracion; allrows=true); println()
    println("tiempo: $(round(t, digits=1)) s")
end
