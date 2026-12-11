

"""
    softplus(z)

Version numericamente estable de `log(1 + exp(z))` para expresiones de JuMP.
Para `z >= 30` usa `z` (identico a precision de maquina) y evita que `exp`
desborde a `Inf`, lo que hace fallar a Ipopt con INVALID_MODEL.
Se usa `ifelse` en vez de `max`/`abs` porque estos ultimos empeoran mucho
la convergencia de Ipopt.
"""
function softplus(z)
    return JuMP.op_ifelse(JuMP.op_greater_than_or_equal_to(z, 30), z, log(1 + exp(z)))
end


"""
    objective_wls(pm)

Mínimos cuadrados ponderados: `J = Σ ((z - h(x)) / σ)²` sobre `ref(pm, :measurements)`
(armadas con `build_measurements!`). `h(x)` es la suma de `pg` de los generadores, de `p`
en los arcos del intercambio, `pd` de la carga (pseudo-medición) o la suma de `pd` de las
cargas de las áreas de la región.
"""
function objective_wls(pm::_PM.AbstractPowerModel, nw=nw_id_default)
    J = 0.0

    pg = var(pm, nw, :pg)
    p = var(pm, nw, :p)
    pd = var(pm, nw, :pd)
    gen_ids = Set(ids(pm, nw, :gen))
    arcs = Set(p.axes[1])
    area_load = ref(pm, nw, :area_load)
    load_ids = Set(ids(pm, nw, :load))

    for (_, m) in ref(pm, nw, :measurements)
        if m["tipo"] in ("generacion", "pseudo_generacion")
            indices = [g for g in m["componentes"] if g in gen_ids]
            isempty(indices) && continue
            h = sum(pg[g] for g in indices)
        elseif m["tipo"] == "intercambio"
            # Las ramas fuera de servicio no están en `arcs`. Si quedan ramas en servicio
            # (p.ej. transformadores en paralelo) éstas llevan todo el intercambio.
            indices = [a for a in m["componentes"] if a in arcs]
            if isempty(indices)
                @warn "intercambio $(m["nombre"]) omitido: todas sus ramas están fuera de servicio"
                continue
            end
            h = sum(p[a] for a in indices)
        elseif m["tipo"] == "pseudo_carga"
            l = m["componentes"][1]
            l in load_ids || continue
            h = pd[l]
        elseif m["tipo"] == "demanda_region"
            indices = [l for area in m["componentes"] for l in get(area_load, area, [])]
            isempty(indices) && continue
            h = sum(pd[l] for l in indices)
        else
            error("tipo de medición desconocido: $(m["tipo"])")
        end
        J += ((m["z"] - h) / m["sigma"])^2
    end

    return J
end


function objective_transformer_voltage_control(pm::_PM.AbstractPowerModel, nw=nw_id_default)
    objective = 0.0
    n = 0
    for (i, brn) in ref(pm, nw, :branch)
        if haskey(brn, "control_bus")
            control_bus = brn["control_bus"]
            control_bus == 0 && continue

            u    = var(pm, nw, :vm, control_bus)
            umax = brn["vm_max"]
            umin = brn["vm_min"]

            rho = 1.00
            alpha = 50
            p_low  = rho/alpha * softplus(alpha * (umin - u))
            p_high = rho/alpha * softplus(alpha * (u - umax))

            objective += (p_low + p_high)
            n += 1
        end
    end
    return n > 0 ? objective / n : 0.0
end


"""
    _penalidad_movimiento(dt, eps)

Pseudo-Huber `sqrt(dt² + eps²)/eps - 1`: cuadrática para `|dt| ≪ eps` y lineal para
`|dt| ≫ eps`, así que favorece mover pocos elementos. Es convexa; la anterior,
`dt²/(dt² + eps²)`, tenía curvatura negativa para `|dt| > eps/√3` y obligaba a Ipopt a
regularizar el Hessiano.
"""
_penalidad_movimiento(dt, eps) = sqrt(dt^2 + eps^2) / eps - 1


function objective_transformer_movement(pm::_PM.AbstractPowerModel, nw=nw_id_default)
    eps  = 0.0125
    loss = 0.0
    n = 0
    for (i, branch) in ref(pm, nw, :branch)

        source_id = branch["source_id"]
        # source_id == ["T3", 211, 261, 222, "2 ", 1] && Main.@infiltrate

        tm = var(pm, nw, :tm, i)
        is_fixed(tm) && continue
        t0 = branch["tm_start"]
        dt = tm - t0
        loss += _penalidad_movimiento(dt, eps)
        n += 1
    end
    return n > 0 ? loss / n : 0.0
end


function objective_shunt_voltage_control(pm::_PM.AbstractPowerModel, nw=nw_id_default)
    objective = 0.0
    n = 0
    for (i, shunt) in ref(pm, nw, :shunt)

        # ñshunt["source_id"][1] == "SWS" && Main.@infiltrate
        if haskey(shunt, "mode")
            shunt["mode"] <= 0 && continue
            bus = shunt["shunt_bus"]

            u    = var(pm, nw, :vm, bus)
            umax = shunt["vm_max"]
            umin = shunt["vm_min"]

            rho = 0.01
            alpha = 50
            p_low  = rho/alpha * softplus(alpha * (umin - u))
            p_high = rho/alpha * softplus(alpha * (u - umax))

            objective += (p_low + p_high)
            n += 1
        end
    end
    return n > 0 ? objective / n : 0.0
end


function objective_shunt_movement(pm::_PM.AbstractPowerModel, nw=nw_id_default)
    eps  = 0.5
    loss = 0.0
    n = 0
    for (i, shunt) in ref(pm, nw, :shunt)
        bs = var(pm, nw, :bs, i)
        is_fixed(bs) && continue
        b0 = shunt["bs_start"]
        dt = bs - b0
        loss += _penalidad_movimiento(dt, eps)
        n += 1
    end
    return n > 0 ? loss / n : 0.0
end


function objective_bus_voltage_band(pm::_PM.AbstractPowerModel, nw=nw_id_default)
    objective = 0
    n = 0
    eta = 1e-4
    for (i, bus) in ref(pm, nw, :bus)
        v_lim = 1.0
        dv = max(bus["vmax"] - bus["vmin"], eta)
        vm = var(pm, nw, :vm, i)

        u = vm
        umin = bus["vmin"]
        umax = bus["vmax"]

        # generadores en 0.95 - 1.05
        if length(ref(pm, nw, :bus_gens, i)) > 0
            umin = 0.95
            umax = 1.05
        end

        rho = 0.01
        alpha = 50
        p_low  = rho/alpha * softplus(alpha * (umin - u))
        p_high = rho/alpha * softplus(alpha * (u - umax))
        objective += (p_low + p_high)

        # objective += (vm - v_lim)^2 / dv
        n += 1

    end
    return n > 0 ? objective / n : 0.0
end


function objective_gen_reactive_power_reserve(pm::_PM.AbstractPowerModel, nw=nw_id_default)
    loss = 0.0
    n = 0

    for (i, gen) in ref(pm, nw, :gen)
        q = var(pm, nw, :qg, i)
        q_max = gen["qmax"]
        q_min = gen["qmin"]

        if q_max > 0
            q_max *= 0.8
        end

        if q_min < 0
            q_min *= 0.8
        end

        eps = 1e-2
        rho = 1.00
        alpha = 30.0
        loss += rho/alpha * softplus(alpha * (q_min - q))
        loss += rho/alpha * softplus(alpha * (q - q_max))
        n += 1
    end

    return n > 0 ? loss / n : 0.0
end

