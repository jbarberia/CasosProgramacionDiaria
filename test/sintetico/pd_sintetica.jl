"""
PD sintética: arma los CSV de la programación diaria a partir del estado de un caso de
PSSE ya resuelto (la "verdad"), con el mismo formato que la PD de CAMMESA.

La PD se comprime en `PDyymmdd.zip`, así que el pipeline normal la lee sin cambios con
`get_programacion_diaria(fecha; cache_dir=dir)`.
"""

using Random
using ZipFile

const HORAS_PD = ["H" * lpad(h, 2, '0') for h in 1:24]


"Fila de la PD con el mismo valor en las 24 horas"
_fila_pd(campos::NamedTuple, valor) = merge(campos, NamedTuple{Tuple(Symbol.(HORAS_PD))}(ntuple(_ -> valor, 24)))


"Índice `[bus, id]` → generador, como en `map_generators_to_case!`"
_gen_por_source(data) = Dict(gen["source_id"][2:end] => gen for (_, gen) in data["gen"])


"Índice `source_id[2:end]` → rama, como en `map_flows_to_case!`"
_rama_por_source(data) = Dict(brn["source_id"][2:end] => brn for (_, brn) in data["branch"])


"Barras originales de PSSE que representa una barra de PowerModels (agrupadas incluidas)"
function _barras_originales(bus)
    sid = bus["source_id"]
    sid[1] in ("BU", "GROUPEDBUS") && return Int[b for b in sid[2:end]]
    return Int[]
end


"""
Flujo de un corredor como lo calcula h(x) en el estimador: `map_flows_to_case!` arma
los arcos `(i, f_bus, t_bus)`, así que es Σ `pf` de cada rama en servicio.
"""
function _flujo_corredor(ramas, flows)
    p = 0.0
    for brn in ramas
        brn["br_status"] == 0 && continue
        p += flows[string(brn["index"])]["pf"]
    end
    return p
end


"""
    armar_pd_sintetica(data, fecha, dir; ruido=0.0, rng=Xoshiro(1234))

Escribe en `dir` la PD sintética que reproduce el estado de `data` (un caso de PSSE
abierto con `cargar_verdad`, es decir con la topología propagada y sin `prepare_case!`) y la comprime en
`dir/PDyymmdd.zip`. Todas las horas llevan el mismo valor.

- `VALORES_GENERADORES`: Σ pg (MW) de las máquinas en servicio de cada nemo de
  `valores_generadores.json`.
- `MAQHID_DESPACHADAS`: máquinas en servicio de cada central de `maqhid.json`.
- `INTERCONEXIONES`: flujo de cada corredor de `intercambios.json`, en su primer par
  de nodos de la PD (0 en los demás pares).
- `BALANCE`: demanda neta por región de `balance.json` (Σ pd de las cargas de sus áreas, más
  lo que `map_summary_to_case!` descuenta por la sección `RESTAR`).

Con `ruido > 0` suma `ruido·σ·ε` (ε ~ N(0,1)) a cada valor, con el σ de `pesos.json`.

Devuelve `(zip, advertencias)`: `advertencias` es un DataFrame con lo que la PD no puede
reproducir exactamente (corredores con varios pares o pares compartidos, grupos con parte
de las máquinas apagadas, centrales hidro con otras máquinas en servicio).
"""
function armar_pd_sintetica(data, fecha::DateTime, dir::AbstractString; ruido=0.0, rng=Xoshiro(1234))
    config = CasosProgramacionDiaria.get_configuration_data()
    pesos = config["pesos"]
    baseMVA = data["baseMVA"]
    mkpath(dir)

    advertencias = DataFrame(tipo=String[], nombre=String[], detalle=String[])
    advertir!(tipo, nombre, detalle) = push!(advertencias, (tipo, nombre, detalle))
    sigma(rel, base_mw, min_mw) = max(rel * abs(base_mw), min_mw)
    ruidoso(valor, σ) = ruido > 0 ? valor + ruido * σ * randn(rng) : valor

    gens = _gen_por_source(data)
    en_servicio(sid) = haskey(gens, sid) && gens[sid]["gen_status"] != 0

    # --- MAQHID_DESPACHADAS ---
    df_maqhid = DataFrame()
    for central in sort(collect(keys(config["maqhid"])))
        sids = config["maqhid"][central]
        prendidas = [sid for sid in sids if en_servicio(sid)]
        n = length(prendidas)
        # map_generators_to_case! prende las primeras n de la lista (salvo Salto Grande)
        primeras = [sid for sid in sids if haskey(gens, sid)][1:min(n, end)]
        if central != "SGDEHIAR" && Set(primeras) != Set(prendidas)
            advertir!("hidro_orden", central, "en servicio $(prendidas), el mapeo prende $(primeras)")
        end
        faltan = [sid for sid in sids if !haskey(gens, sid)]
        isempty(faltan) || advertir!("gen_inexistente", central, "máquinas que no están en el caso: $(faltan)")
        push!(df_maqhid, _fila_pd((CENTRAL=central,), n))
    end

    # --- VALORES_GENERADORES ---
    df_valores = DataFrame()
    mapeados = Set{Any}()
    for nemo in sort(collect(keys(config["valores_generadores"])))
        sids = [sid for sid in config["valores_generadores"][nemo] if haskey(gens, sid)]
        union!(mapeados, sids)
        prendidas = [sid for sid in sids if en_servicio(sid)]
        p = sum((gens[sid]["pg"] for sid in prendidas); init=0.0) * baseMVA
        if !isempty(prendidas) && length(prendidas) < length(sids)
            advertir!("grupo_parcial", nemo, "$(length(prendidas)) de $(length(sids)) máquinas en servicio: $(prendidas)")
        end
        if !isempty(prendidas) && ruido > 0
            pmax_mw = sum(gens[sid]["pmax"] for sid in prendidas) * baseMVA
            pg = get(pesos["generador"], CasosProgramacionDiaria._tecnologia(nemo), pesos["generador"]["default"])
            p = max(ruidoso(p, sigma(pg["rel_pmax"], pmax_mw, pg["min_mw"])), 0.0)
        end
        push!(df_valores, _fila_pd((REGION="SIN", AGENTE="SINTETICO", GRUPO=nemo, TIPO=""), p))
    end

    # generación del caso que la PD no puede representar (sin nemo)
    for (sid, gen) in sort(collect(gens), by=x -> x[2]["index"])
        sid in mapeados && continue
        gen["gen_status"] == 0 && continue
        abs(gen["pg"]) * baseMVA < 1 && continue
        advertir!("gen_sin_nemo", join(strip.(string.(sid)), " "), "$(round(gen["pg"] * baseMVA, digits=1)) MW sin medición en la PD")
    end

    # --- INTERCONEXIONES ---
    ramas = _rama_por_source(data)
    flows = calc_branch_flow_ac(data)["branch"]
    valores_par = Dict{Vector{String},Float64}()
    duenio_par = Dict{Vector{String},String}()
    p_int = pesos["intercambio"]
    for name in sort(collect(keys(config["intercambios"])))
        startswith(name, "_") && continue
        corredor = config["intercambios"][name]
        brns = [get(ramas, sid[2:end], nothing) for sid in corredor["PSSE"]]
        if any(isnothing, brns)
            advertir!("corredor_sin_ramas", name, "ramas que no están en el caso")
            continue
        end
        p = _flujo_corredor(brns, flows) * baseMVA
        pc = CasosProgramacionDiaria._pesos_corredor(p_int, name)
        p = ruidoso(p, sigma(pc["rel"], p, pc["min_mw"]))
        # inverso de map_flows_to_case!: la PD no ve esta generación detrás del corredor
        p += something(CasosProgramacionDiaria._generacion_programada(
            Dict("VALORES_GENERADORES" => df_valores), get(corredor, "RESTAR_GENERACION", []), "H01"), 0.0)
        pares = [String.(par) for par in corredor["PD"]]
        length(pares) > 1 && advertir!("corredor_varios_pares", name, "todo el flujo en $(pares[1]), 0 en $(pares[2:end])")
        for (k, par) in enumerate(pares)
            clave = sort(par)
            signo = par == clave ? 1.0 : -1.0
            valor = k == 1 ? p : 0.0
            if haskey(valores_par, clave)
                advertir!("par_compartido", name, "el par $(par) ya lo usa $(duenio_par[clave]): queda su valor")
                continue
            end
            valores_par[clave] = signo * valor
            duenio_par[clave] = name
        end
    end
    df_inter = DataFrame()
    for (par, valor) in sort(collect(valores_par), by=first)
        push!(df_inter, _fila_pd((RGE1="SIN", RGE2="SIN", NODO1=par[1], NODO2=par[2]), valor))
    end

    # --- BALANCE ---
    area_de(load) = data["bus"][string(load["load_bus"])]["area"]
    pd_area = Dict{Int,Float64}()
    for (_, load) in data["load"]
        get(load, "status", 1) == 0 && continue
        pd_area[area_de(load)] = get(pd_area, area_de(load), 0.0) + load["pd"] * baseMVA
    end
    pb = pesos["demanda_region"]
    tablas_resta = Dict("VALORES_GENERADORES" => df_valores, "INTERCONEXIONES" => df_inter)
    restar = get(config["balance"], "RESTAR", Dict())
    df_balance = DataFrame()
    for rge in sort(collect(keys(config["balance"]["RGE"])))
        areas = config["balance"]["RGE"][rge]
        pd = sum((get(pd_area, a, 0.0) for a in areas); init=0.0)
        pr = CasosProgramacionDiaria._pesos_region(pb, rge)
        isempty(areas) || (pd = ruidoso(pd, sigma(pr["rel"], pd, pr["min_mw"])))
        # inverso de map_summary_to_case!: la demanda neta de la PD incluye lo que se mide aparte
        pd += something(CasosProgramacionDiaria._demanda_a_restar(get(restar, rge, Dict()), tablas_resta, "H01"), 0.0)
        push!(df_balance, _fila_pd((TIPO="D", RGE=rge, VARIABLE="Demanda Neta"), pd))
    end

    # --- escritura ---
    tablas = [
        "VALORES_GENERADORES" => df_valores,
        "MAQHID_DESPACHADAS" => df_maqhid,
        "INTERCONEXIONES" => df_inter,
        "BALANCE" => df_balance,
        "fecha_revista" => DataFrame(FECHA=[Dates.format(fecha, "dd/mm/yyyy")]),
    ]
    zipfile = joinpath(dir, CasosProgramacionDiaria.pd_zip_filename(fecha))
    w = ZipFile.Writer(zipfile)
    try
        for (nombre, df) in tablas
            csv = joinpath(dir, "$nombre.csv")
            CSV.write(csv, df)
            f = ZipFile.addfile(w, "$nombre.csv"; method=ZipFile.Deflate)
            write(f, read(csv))
        end
    finally
        close(w)
    end
    CSV.write(joinpath(dir, "advertencias.csv"), advertencias)
    return zipfile, advertencias
end
