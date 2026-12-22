"""
Tabla de mediciones del estimador de estado.

Cada medición es un Dict con:
- `index`, `tipo` ("generacion", "intercambio", "demanda_region", "pseudo_carga"
  o "pseudo_generacion"), `nombre`
- `z`: valor programado en la PD o pseudo-medición (pu)
- `sigma`: desvío estándar (pu), según src/config/pesos.json
- `componentes`: generadores, arcos `(i, f, t)` o áreas que la componen

El estimador minimiza `J = Σ ((z - h(x)) / σ)²` (WLS, Abur & Expósito, sec. 2.4).
"""


"Tecnología del generador a partir del nemo (caracteres 5-6, p.ej. COSTTG08 → TG)"
_tecnologia(nemo::AbstractString) = length(nemo) >= 6 ? nemo[5:6] : ""


"""
`rel` y `min_mw` del σ de un corredor: los de `por_corredor[nombre]` si está (calibrados con
`test/calibracion/calibrar_pesos.jl`), y si no los generales de `intercambio`.
"""
function _pesos_corredor(p_intercambio, nombre)
    return merge(p_intercambio, get(get(p_intercambio, "por_corredor", Dict()), nombre, Dict()))
end


"""
`rel` y `min_mw` del σ de la demanda neta de una región: los de `por_region[nombre]` si está
(p. ej. GBA, cuya demanda casi solo la fija el total de la PD), y si no los generales.
"""
function _pesos_region(p_demanda, nombre)
    return merge(p_demanda, get(get(p_demanda, "por_region", Dict()), nombre, Dict()))
end


"σ = max(rel · |base|, min_mw), en pu"
function _sigma(rel, base_mw, min_mw, baseMVA)
    return max(rel * abs(base_mw), min_mw) / baseMVA
end


"""
    build_measurements!(data)

Arma `data["measurements"]` a partir de lo mapeado por `map_generators_to_case!`
(`pg_des` y `nemo`), `map_flows_to_case!` (`flows`) y `map_summary_to_case!` (`area_totals`).
"""
function build_measurements!(data::Dict{String,Any})
    baseMVA = data["baseMVA"]
    pesos = get_configuration_data()["pesos"]
    measurements = Dict{String,Any}()

    function agregar!(tipo, nombre, z, sigma, componentes)
        index = length(measurements) + 1
        measurements[string(index)] = Dict{String,Any}(
            "index" => index,
            "tipo" => tipo,
            "nombre" => nombre,
            "z" => z,
            "sigma" => sigma,
            "componentes" => componentes,
        )
    end

    # generación: una medición por grupo de la PD (nemo), sobre las unidades en servicio
    grupos = Dict{String,Vector{Int}}()
    for (i, gen) in data["gen"]
        haskey(gen, "pg_des") || continue
        gen["gen_status"] == 0 && continue
        nemo = get(gen, "nemo", "")
        isempty(nemo) && continue
        push!(get!(grupos, nemo, Int[]), gen["index"])
    end
    pesos_gen = pesos["generador"]
    for nemo in sort(collect(keys(grupos)))
        indices = sort(grupos[nemo])
        z = sum(data["gen"][string(g)]["pg_des"] for g in indices)
        pmax_mw = sum(data["gen"][string(g)]["pmax"] for g in indices) * baseMVA
        p = get(pesos_gen, _tecnologia(nemo), pesos_gen["default"])
        agregar!("generacion", nemo, z, _sigma(p["rel_pmax"], pmax_mw, p["min_mw"], baseMVA), indices)
    end

    # intercambios programados
    for (_, flow) in sort(collect(get(data, "flows", Dict())), by = x -> x[2]["index"])
        z = flow["p_des"]
        p = _pesos_corredor(pesos["intercambio"], flow["name"])
        agregar!("intercambio", flow["name"], z, _sigma(p["rel"], z * baseMVA, p["min_mw"], baseMVA), flow["branches"])
    end

    # demanda neta por región
    for (k, total) in sort(collect(get(data, "area_totals", Dict())), by = x -> parse(Int, x[1]))
        z = total["pd"]
        nombre = get(total, "nombre", "region_$k")
        p = _pesos_region(pesos["demanda_region"], nombre)
        agregar!("demanda_region", nombre, z, _sigma(p["rel"], z * baseMVA, p["min_mw"], baseMVA), total["areas"])
    end

    _agregar_pseudo_cargas!(agregar!, data, pesos["pseudo_carga"])
    _agregar_pseudo_generacion!(agregar!, data, pesos["pseudo_generacion"])

    data["measurements"] = measurements
    return measurements
end


"""
Pseudo-mediciones de los generadores sin medición de la PD (sin `pg_des`).

Sin ellas esos generadores quedan libres entre pmin y pmax sin costo, y el estimador
los usa como fuente o sumidero arbitrario (p.ej. máquinas de Uruguay a pmax empujando
flujo hacia GBA). Cada uno recibe `z = pg_base · k_gen`, acotado a [pmin, pmax], con
`k_gen = Σ pg_des / Σ pg_base` de los generadores que sí tienen medición (escala global
de la generación respecto del caso base).
"""
function _agregar_pseudo_generacion!(agregar!, data, p)
    baseMVA = data["baseMVA"]
    en_servicio = [gen for (_, gen) in data["gen"] if gen["gen_status"] != 0]

    medidos = [gen for gen in en_servicio if haskey(gen, "pg_des")]
    base = sum((gen["pg"] for gen in medidos); init=0.0)
    k = abs(base) < 1e-6 ? 1.0 : sum(gen["pg_des"] for gen in medidos) / base
    if !(0.3 <= k <= 3.0)
        @warn "factor de escala global de la generación k = $(round(k, digits=2)) fuera de [0.3, 3]"
    end

    for gen in sort(en_servicio, by = g -> g["index"])
        haskey(gen, "pg_des") && continue
        nombre = join(strip.(string.(gen["source_id"])), " ")
        pmax_mw = gen["pmax"] * baseMVA
        z = clamp(gen["pg"] * k, gen["pmin"], gen["pmax"])
        agregar!("pseudo_generacion", nombre, z, _sigma(p["rel_pmax"], pmax_mw, p["min_mw"], baseMVA), [gen["index"]])
    end
end


"Carga con demanda fija (límites `pd_min == pd_max`, p.ej. servicios auxiliares)"
_carga_fija(load) = haskey(load, "pd_min") && haskey(load, "pd_max") && load["pd_min"] == load["pd_max"]


"""
Pseudo-mediciones de carga (Abur & Expósito, sec. 1.3).

La demanda de cada barra no es observable con los totales regionales: sin estas
pseudo-mediciones el estimador concentra la demanda en pocas barras. Cada carga
recibe `z = pd_base · k_región`, con `k_región` tal que la suma reproduce la demanda
neta programada de la región (descontando las cargas fijas), y un σ grande para que
el total regional siga mandando y la pseudo-medición solo decida el reparto.
Las cargas fuera de una región con total (p.ej. Uruguay) usan el factor global
`k = Σ (demanda programada - fijas) / Σ escalables` de todas las regiones.
El σ se puede ajustar por región con `por_region` (p.ej. GBA, sin mediciones en 132 kV).

No llevan pseudo-medición las cargas fuera de servicio, las fijas y las de `fp_libre`
(interconexiones y traslados, determinados por los intercambios).
"""
function _agregar_pseudo_cargas!(agregar!, data, p)
    baseMVA = data["baseMVA"]
    area_de(load) = data["bus"][string(load["load_bus"])]["area"]

    candidatas = [load for (_, load) in data["load"]
                  if get(load, "status", 1) != 0 && !get(load, "fp_libre", false)]

    # factor de escala y σ por región
    factor = Dict{Int,Float64}()
    p_area = Dict{Int,Any}()
    objetivo_total = 0.0
    escalable_total = 0.0
    for (_, total) in get(data, "area_totals", Dict())
        areas = Set(total["areas"])
        nombre = get(total, "nombre", "")
        en_region = [l for l in candidatas if area_de(l) in areas]
        fijas = sum((l["pd"] for l in en_region if _carga_fija(l)); init=0.0)
        escalables = sum((l["pd"] for l in en_region if !_carga_fija(l)); init=0.0)
        objetivo_total += total["pd"] - fijas
        escalable_total += escalables
        if abs(escalables) < 1e-6
            @warn "región $nombre: sin demanda escalable, pseudo-mediciones con k = 1"
            k = 1.0
        else
            k = (total["pd"] - fijas) / escalables
        end
        if !(0.3 <= k <= 3.0)
            @warn "región $nombre: factor de escala de la demanda k = $(round(k, digits=2)) fuera de [0.3, 3]"
        end
        p_region = merge(p, get(get(p, "por_region", Dict()), nombre, Dict()))
        for a in areas
            factor[a] = k
            p_area[a] = p_region
        end
    end

    # cargas fuera de las regiones de la PD (p.ej. Uruguay): escala global del SADI
    k_global = abs(escalable_total) < 1e-6 ? 1.0 : objetivo_total / escalable_total

    for load in sort(candidatas, by = l -> l["index"])
        _carga_fija(load) && continue
        a = area_de(load)
        z = load["pd"] * get(factor, a, k_global)
        pa = get(p_area, a, p)
        nombre = join(strip.(string.(load["source_id"])), " ")
        agregar!("pseudo_carga", nombre, z, _sigma(pa["rel"], z * baseMVA, pa["min_mw"], baseMVA), [load["index"]])
    end
end


"""
    measurement_report(data, solution)

Residuos de cada medición en la solución del estimador: `z`, `h(x̂)`, `r = z - h`,
`σ` (en MW) y `r/σ`. `J = sum(abs2, df.r_sigma)` es el término WLS del objetivo.
`cota_activa` indica si alguna unidad de una medición de generación quedó en pmin/pmax.
"""
function measurement_report(data::Dict{String,Any}, solution::Dict{String,Any}; tol=1e-4)
    baseMVA = data["baseMVA"]
    sol_gen = get(solution, "gen", Dict())
    sol_branch = get(solution, "branch", Dict())
    sol_load = get(solution, "load", Dict())

    filas = []
    for (_, m) in sort(collect(data["measurements"]), by = x -> x[2]["index"])
        h = 0.0
        cota = ""
        presentes = 0
        if m["tipo"] in ("generacion", "pseudo_generacion")
            for g in m["componentes"]
                s = get(sol_gen, string(g), nothing)
                s === nothing && continue
                gen = data["gen"][string(g)]
                h += s["pg"]
                presentes += 1
                s["pg"] >= gen["pmax"] - tol && (cota = "pmax")
                s["pg"] <= gen["pmin"] + tol && (cota = "pmin")
            end
        elseif m["tipo"] == "intercambio"
            for (i, f, t) in m["componentes"]
                s = get(sol_branch, string(i), nothing)
                s === nothing && continue
                h += data["branch"][string(i)]["f_bus"] == f ? s["pf"] : s["pt"]
                presentes += 1
            end
        elseif m["tipo"] == "pseudo_carga"
            s = get(sol_load, string(m["componentes"][1]), nothing)
            if s !== nothing
                h += s["pd"]
                presentes += 1
            end
        elseif m["tipo"] == "demanda_region"
            areas = Set(m["componentes"])
            for (i, s) in sol_load
                load = data["load"][i]
                data["bus"][string(load["load_bus"])]["area"] in areas || continue
                h += s["pd"]
                presentes += 1
            end
        end
        presentes == 0 && continue

        r = m["z"] - h
        push!(filas, (
            index = m["index"],
            tipo = m["tipo"],
            nombre = m["nombre"],
            z_mw = m["z"] * baseMVA,
            h_mw = h * baseMVA,
            r_mw = r * baseMVA,
            sigma_mw = m["sigma"] * baseMVA,
            r_sigma = r / m["sigma"],
            cota_activa = cota,
        ))
    end
    return DataFrame(filas)
end
