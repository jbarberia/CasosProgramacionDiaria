


"Fija que la demanda en un area no se mueva"
function constraint_load_area(pm::_PM.AbstractPowerModel, n::Int; nw::Int=nw_id_default)
    lf = _PM.var(pm, nw, :area_load_factor, n)    
    JuMP.@constraint(pm.model, lf == 1)
end


"Fija que la demanda en una zona no se mueva"
function constraint_load_zone(pm::_PM.AbstractPowerModel, n::Int; nw::Int=nw_id_default)
    lf = _PM.var(pm, nw, :zone_load_factor, n)    
    JuMP.@constraint(pm.model, lf == 1)
end


"""
Cargas ficticias que trasladan potencia entre barras (p.ej. generación de
Agua del Cajón que se traslada de la barra A a la barra B de 132 kV).

Las cargas con la misma clave `"grupo_balance"` (definida en limites.json)
deben sumar cero en P y en Q: lo que se retira de una barra se inyecta en otra.
El rango y el sentido del traslado se fijan con `pd_min`/`pd_max`/`qd_min`/`qd_max`.
"""
function constraint_load_balance_groups(pm::_PM.AbstractPowerModel; nw::Int=nw_id_default)
    grupos = Dict{String, Vector{Int}}()
    for (i, load) in ref(pm, nw, :load)
        grupo = get(load, "grupo_balance", nothing)
        grupo === nothing && continue
        push!(get!(grupos, grupo, Int[]), i)
    end

    pd = var(pm, nw, :pd)
    qd = var(pm, nw, :qd)
    for (grupo, indices) in grupos
        # con una sola carga en servicio no hay traslado posible: queda en cero
        length(indices) < 2 && @warn "grupo_balance $grupo tiene una sola carga en servicio, se fija en cero"
        @constraint(pm.model, sum(pd[i] for i in indices) == 0.0)
        @constraint(pm.model, sum(qd[i] for i in indices) == 0.0)
    end
end

