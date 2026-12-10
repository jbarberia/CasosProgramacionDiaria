function ref_add_area_info!(ref::Dict{Symbol,<:Any}, data::Dict{String,<:Any})
    apply_pm!(_ref_add_area_info!, ref, data; apply_to_subnetworks = true)
end


"Cargas de cada área (`:area_load`), usadas por los totales por área del objetivo."
function _ref_add_area_info!(ref::Dict{Symbol,<:Any}, data::Dict{String,<:Any})
    area = unique([bus["area"] for (i, bus) in ref[:bus]])
    ref[:area] = area

    ref[:area_load] = Dict(a => [] for a in area)
    for (i, load) in ref[:load]
        b = load["load_bus"]
        a = ref[:bus][b]["area"]
        push!(ref[:area_load][a], load["index"])
    end
end
