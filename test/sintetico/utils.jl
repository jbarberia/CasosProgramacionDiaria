"""
Comparación de la estimación contra el estado verdadero del caso sintético.

Todo se cruza por `source_id` (o por número de barra original de PSSE), porque la
verdad y el caso del estimador son casos distintos y sus índices no coinciden.
"""

_sid_str(sid) = join(strip.(string.(sid)), " ")


"""
    cargar_verdad(sav, fecha)

Abre el caso verdadero con `prepare_pm_case` y propaga el estado de la topología:
los componentes de barras aisladas (tipo 4) quedan fuera de servicio. El estimador ya los
descarta al armar el modelo, pero en `data` siguen con estado 1; inv25hr tiene así 9,5 GW
de máquinas "en servicio" que no inyectan nada (p. ej. 49001–49010).
"""
function cargar_verdad(sav, fecha)
    data = prepare_pm_case(sav, fecha)
    PowerModels.propagate_topology_status!(data)
    return data
end


"""
    tomar_demanda!(data, data_prior)

Copia a `data` la demanda (`pd`, `qd`) de `data_prior` carga por carga (por `source_id`).
Sirve para estimar sobre la misma red que la verdad pero con el reparto de demanda de otro
caso como prior: las pseudo-mediciones salen de `pd_base`. Las cargas que no están en
`data_prior` quedan como estaban. Devuelve cuántas se copiaron.
"""
function tomar_demanda!(data, data_prior)
    prior = Dict(l["source_id"] => l for (_, l) in data_prior["load"])
    n = 0
    for (_, load) in data["load"]
        lp = get(prior, load["source_id"], nothing)
        lp === nothing && continue
        load["pd"] = lp["pd"]
        load["qd"] = lp["qd"]
        n += 1
    end
    return n
end


"""
    estimar_sintetico(data, prog, data_verdad, dir, nombre; optimizer_kw...)

Corre `prepare_case!` y el estimador sobre `data` con la PD `prog` y lo compara con
`data_verdad`. Escribe `<dir>/<nombre>_se.log` y `<dir>/<nombre>.xlsx`. Devuelve un
NamedTuple con los resultados, las tablas y un resumen.
"""
function estimar_sintetico(data, prog, data_verdad, dir, nombre; advertencias=DataFrame(), optimizer_kw...)
    prepare_case!(data, prog)
    set_start_values!(data)
    log = joinpath(dir, "$(nombre)_se.log")
    results = run_state_estimation(data, ACPPowerModel, get_optimizer(; output_file=log, optimizer_kw...))
    GC.gc()   # libera el log de Ipopt

    sol = results["solution"]
    topologia = comparar_topologia(data_verdad, data)
    comp = comparar_con_verdad(data_verdad, data, sol)
    ident = identificabilidad(comp.cargas)
    jm = j_mediciones(data, sol)
    resumen = (
        nombre = nombre,
        estado = string(results["termination_status"]),
        iter = iteraciones_ipopt(log),
        j_real = jm.j_real, m_real = jm.m_real,
        j_pseudo = jm.j_pseudo, m_pseudo = jm.m_pseudo,
        rms_dva = _rms(comp.barras.dva),
        max_dva = maximum(abs, comp.barras.dva; init=0.0),
        rms_dvm = _rms(comp.barras.dvm),
        rms_corredor_mw = _rms(filter(isfinite, comp.corredores.error_mw)),
        rms_corredor_sigma = _rms(filter(isfinite, comp.corredores.error_sigma)),
        rms_region_mw = _rms(comp.regiones.error_mw),
        max_region_sigma = maximum(abs, comp.regiones.error_sigma; init=0.0),
        recuperado = 1 - sum(abs, comp.cargas.e_est) / sum(abs, comp.cargas.e_prior),
        diferencias_topologia = nrow(topologia),
    )
    @info "caso sintético $nombre" resumen...

    XLSX.writetable(joinpath(dir, "$nombre.xlsx"),
        "RESUMEN" => DataFrame([resumen]),
        "REGIONES" => comp.regiones,
        "IDENTIFICABILIDAD" => ident,
        "CORREDORES" => comp.corredores,
        "BARRAS" => comp.barras,
        "CARGAS" => comp.cargas,
        "MEDICIONES" => jm.mediciones,
        "TOPOLOGIA" => topologia,
        "ADVERTENCIAS" => advertencias,
        overwrite = true,
    )
    return (; data, results, comp, ident, topologia, jm, resumen)
end


"Región de la PD de cada área, según `data[\"area_totals\"]`"
function _region_de_area(data)
    region = Dict{Int,String}()
    for (_, total) in get(data, "area_totals", Dict())
        for a in total["areas"]
            region[a] = total["nombre"]
        end
    end
    return region
end


"""
Barra original de PSSE → `(vm, va, barra_pm)`. Las barras agrupadas por impedancia cero
repiten la tensión de la barra que las representa. Las barras estrella de los T3 no entran.
"""
function _tensiones_por_barra(data, sol_bus)
    out = Dict{Int,Tuple{Float64,Float64,String}}()
    for (i, bus) in data["bus"]
        bus["bus_type"] == 4 && continue
        s = sol_bus === nothing ? bus : get(sol_bus, i, nothing)
        s === nothing && continue
        for b in _barras_originales(bus)
            out[b] = (s["vm"], s["va"], i)
        end
    end
    return out
end


"""
    comparar_topologia(data_verdad, data_est)

Diferencias de red entre la verdad y el caso del estimador (después de `prepare_case!`,
con el estado de la topología propagado en los dos):
componentes que están en uno solo y diferencias de estado de servicio. Para los
generadores en servicio en un solo caso informa la potencia de la verdad.
"""
function comparar_topologia(data_verdad, data_est)
    baseMVA = data_verdad["baseMVA"]
    data_est = deepcopy(data_est)
    PowerModels.propagate_topology_status!(data_est)
    filas = DataFrame(componente=String[], source_id=String[], verdad=String[], estimador=String[], p_verdad_mw=Float64[])

    estado = Dict("gen" => "gen_status", "load" => "status", "branch" => "br_status", "shunt" => "status")
    for (comp, campo) in estado
        v = Dict(x["source_id"] => x for (_, x) in data_verdad[comp])
        e = Dict(x["source_id"] => x for (_, x) in data_est[comp])
        for sid in sort(collect(union(keys(v), keys(e))), by=_sid_str)
            xv = get(v, sid, nothing)
            xe = get(e, sid, nothing)
            sv = xv === nothing ? "no existe" : string(get(xv, campo, 1))
            se = xe === nothing ? "no existe" : string(get(xe, campo, 1))
            sv == se && continue
            # componentes fuera de servicio en un caso e inexistentes en el otro: no importan
            sv in ("0", "no existe") && se in ("0", "no existe") && continue
            p = 0.0
            if xv !== nothing && get(xv, campo, 1) != 0
                comp == "gen" && (p = xv["pg"] * baseMVA)
                comp == "load" && (p = xv["pd"] * baseMVA)
            end
            push!(filas, (comp, _sid_str(sid), sv, se, p))
        end
    end

    # barras: por número original (las agrupaciones por impedancia cero pueden diferir)
    bv = Set(b for (_, bus) in data_verdad["bus"] if bus["bus_type"] != 4 for b in _barras_originales(bus))
    be = Set(b for (_, bus) in data_est["bus"] if bus["bus_type"] != 4 for b in _barras_originales(bus))
    for b in sort(collect(setdiff(bv, be)))
        push!(filas, ("bus", string(b), "1", "no existe / aislada", 0.0))
    end
    for b in sort(collect(setdiff(be, bv)))
        push!(filas, ("bus", string(b), "no existe / aislada", "1", 0.0))
    end
    return filas
end


"""
    comparar_con_verdad(data_verdad, data_est, sol)

Compara la solución del estimador `sol` (sobre `data_est`, ya con `prepare_case!`) con el
estado de `data_verdad`. Devuelve un NamedTuple de DataFrames: `barras`, `corredores`,
`regiones` y `cargas` (en MW y rad).
"""
function comparar_con_verdad(data_verdad, data_est, sol)
    baseMVA = data_est["baseMVA"]
    region = _region_de_area(data_est)
    medicion = Dict((m["tipo"], m["nombre"]) => m for (_, m) in data_est["measurements"])

    # --- barras ---
    tv = _tensiones_por_barra(data_verdad, nothing)
    te = _tensiones_por_barra(data_est, sol["bus"])
    ref = first(i for (i, bus) in data_est["bus"] if bus["bus_type"] == 3)
    ref_orig = [b for b in _barras_originales(data_est["bus"][ref]) if haskey(tv, b)]
    comunes = sort(collect(intersect(keys(tv), keys(te))))
    # ángulos referidos a la barra de referencia del estimador (o a la mediana si no está en la verdad)
    desplazamiento = isempty(ref_orig) ?
        sort([te[b][2] - tv[b][2] for b in comunes])[div(length(comunes) + 1, 2)] :
        te[ref_orig[1]][2] - tv[ref_orig[1]][2]
    barras = DataFrame(
        bus = comunes,
        area = [data_est["bus"][te[b][3]]["area"] for b in comunes],
        vm_verdad = [tv[b][1] for b in comunes],
        vm_est = [te[b][1] for b in comunes],
        va_verdad = [tv[b][2] for b in comunes],
        va_est = [te[b][2] - desplazamiento for b in comunes],
    )
    barras.dvm = barras.vm_est .- barras.vm_verdad
    barras.dva = barras.va_est .- barras.va_verdad
    sort!(barras, :dva, by=abs, rev=true)

    # --- corredores ---
    flujos_v = calc_branch_flow_ac(data_verdad)["branch"]
    rama_v = Dict(b["source_id"] => b for (_, b) in data_verdad["branch"])
    corredores = DataFrame(nombre=String[], z_mw=Float64[], verdad_mw=Float64[], est_mw=Float64[], sigma_mw=Float64[], orientacion_distinta=Bool[])
    for (_, flow) in sort(collect(data_est["flows"]), by=x -> x[2]["index"])
        p_est = 0.0
        p_v = 0.0
        distinta = false
        for (i, f, _) in flow["branches"]
            brn = data_est["branch"][string(i)]
            brn["br_status"] == 0 && continue
            s = get(sol["branch"], string(i), nothing)
            s !== nothing && (p_est += brn["f_bus"] == f ? s["pf"] : s["pt"])
            bv = get(rama_v, brn["source_id"], nothing)
            (bv === nothing || bv["br_status"] == 0) && continue
            p_v += flujos_v[string(bv["index"])]["pf"]
            # la verdad y el estimador miden la rama desde barras originales distintas
            orig_e = _barras_originales(data_est["bus"][string(brn["f_bus"])])
            orig_v = _barras_originales(data_verdad["bus"][string(bv["f_bus"])])
            distinta |= !isempty(orig_e) && !isempty(orig_v) && isempty(intersect(orig_e, orig_v))
        end
        m = get(medicion, ("intercambio", flow["name"]), nothing)
        σ = m === nothing ? NaN : m["sigma"] * baseMVA
        push!(corredores, (flow["name"], flow["p_des"] * baseMVA, p_v * baseMVA, p_est * baseMVA, σ, distinta))
    end
    corredores.error_mw = corredores.est_mw .- corredores.verdad_mw
    corredores.error_sigma = corredores.error_mw ./ corredores.sigma_mw

    # --- regiones ---
    area_v(load) = data_verdad["bus"][string(load["load_bus"])]["area"]
    regiones = DataFrame(region=String[], z_mw=Float64[], verdad_mw=Float64[], est_mw=Float64[], sigma_mw=Float64[])
    for (_, total) in sort(collect(get(data_est, "area_totals", Dict())), by=x -> x[2]["nombre"])
        areas = Set(total["areas"])
        isempty(areas) && continue
        pv = sum((l["pd"] for (_, l) in data_verdad["load"] if get(l, "status", 1) != 0 && area_v(l) in areas); init=0.0)
        pe = sum((s["pd"] for (i, s) in sol["load"] if data_est["bus"][string(data_est["load"][i]["load_bus"])]["area"] in areas); init=0.0)
        m = get(medicion, ("demanda_region", total["nombre"]), nothing)
        σ = m === nothing ? NaN : m["sigma"] * baseMVA
        push!(regiones, (total["nombre"], total["pd"] * baseMVA, pv * baseMVA, pe * baseMVA, σ))
    end
    regiones.error_mw = regiones.est_mw .- regiones.verdad_mw
    regiones.error_sigma = regiones.error_mw ./ regiones.sigma_mw

    # --- cargas (con pseudo-medición, en servicio en los dos casos) ---
    pseudo = Dict(m["componentes"][1] => m for (_, m) in data_est["measurements"] if m["tipo"] == "pseudo_carga")
    carga_v = Dict(l["source_id"] => l for (_, l) in data_verdad["load"] if get(l, "status", 1) != 0)
    cargas = DataFrame(source_id=String[], area=Int[], region=String[], verdad_mw=Float64[], z_pseudo_mw=Float64[], est_mw=Float64[], base_mw=Float64[])
    for (i, load) in data_est["load"]
        m = get(pseudo, load["index"], nothing)
        m === nothing && continue
        lv = get(carga_v, load["source_id"], nothing)
        lv === nothing && continue
        s = get(sol["load"], i, nothing)
        s === nothing && continue
        a = data_est["bus"][string(load["load_bus"])]["area"]
        push!(cargas, (_sid_str(load["source_id"]), a, get(region, a, "SIN_REGION"),
            lv["pd"] * baseMVA, m["z"] * baseMVA, s["pd"] * baseMVA, load["pd"] * baseMVA))
    end
    cargas.e_est = cargas.est_mw .- cargas.verdad_mw
    cargas.e_prior = cargas.z_pseudo_mw .- cargas.verdad_mw
    sort!(cargas, :e_est, by=abs, rev=true)

    return (; barras, corredores, regiones, cargas)
end


"Correlación de Pearson (sin depender de Statistics)"
function _correlacion(x, y)
    length(x) < 2 && return NaN
    mx, my = sum(x) / length(x), sum(y) / length(y)
    sxy = sum((x .- mx) .* (y .- my))
    sxx = sum(abs2, x .- mx)
    syy = sum(abs2, y .- my)
    return (sxx == 0 || syy == 0) ? NaN : sxy / sqrt(sxx * syy)
end


"""
    identificabilidad(cargas)

Resumen por región de cuánto de la demanda verdadera recuperan las mediciones:
- `recuperado = 1 − Σ|e_est| / Σ|e_prior|`: 1 si lo determinan las mediciones, 0 si la
  estimación queda en la pseudo-medición (prior), negativo si empeora respecto del prior;
- `correlacion` entre `est − z_pseudo` (lo que movió el estimador) y `verdad − z_pseudo`
  (lo que tendría que haber movido).
"""
function identificabilidad(cargas::DataFrame)
    filas = []
    for g in groupby(cargas, :region)
        sum_prior = sum(abs, g.e_prior)
        push!(filas, (
            region = g.region[1],
            cargas = nrow(g),
            demanda_verdad_mw = sum(g.verdad_mw),
            error_prior_mw = sum_prior,
            error_est_mw = sum(abs, g.e_est),
            recuperado = sum_prior > 0 ? 1 - sum(abs, g.e_est) / sum_prior : NaN,
            correlacion = _correlacion(g.est_mw .- g.z_pseudo_mw, g.verdad_mw .- g.z_pseudo_mw),
        ))
    end
    return sort(DataFrame(filas), :recuperado)
end


"J de las mediciones reales y de las pseudo-mediciones, con `measurement_report`"
function j_mediciones(data_est, sol)
    df = measurement_report(data_est, sol)
    reales = .!startswith.(df.tipo, "pseudo")
    return (; j_real = sum(abs2, df.r_sigma[reales]), m_real = count(reales),
              j_pseudo = sum(abs2, df.r_sigma[.!reales]), m_pseudo = count(.!reales), mediciones = df)
end


"Iteraciones de Ipopt leídas del log (`Number of Iterations....`), o -1"
function iteraciones_ipopt(log)
    isfile(log) || return -1
    m = match(r"Number of Iterations\.*:\s*(\d+)", read(log, String))
    return m === nothing ? -1 : parse(Int, m[1])
end


"RMS"
_rms(x) = isempty(x) ? NaN : sqrt(sum(abs2, x) / length(x))
