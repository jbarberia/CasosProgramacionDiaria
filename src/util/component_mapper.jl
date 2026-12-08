"""
Funciones para mapear los componentes de una programacion diaria al caso
"""


"""
Convierte DateTime (00–23) a string horario de PD ("H01"–"H24")
"""
function pd_hour_str(dt::DateTime)
    h = hour(dt)
    return "H" * lpad(h + 1, 2, '0')
end

"""
Obtiene el mapeo manual de componentes de la PD hacia el caso de PSSE
"""
function get_configuration_data()
    root = joinpath(@__DIR__, "..", "config")

    archivos = [
        "maqhid",
        "valores_generadores",
        "balance",
        "intercambios",
        "limites",
    ]

    config_data = Dict{String, Any}()

    for archivo in archivos
        config_data[archivo] = open("$root/$archivo.json") do io 
            data = JSON3.read(io, Dict{String, Any})
        end
    end

    # adjust space padding id in machines
    for category in ["maqhid", "valores_generadores"]
        for (k, v) in config_data[category]
            config_data[category][k] = map(a -> [a[1], rpad(a[2], 2, " ")], v)
        end
    end
    
    return config_data
end


"""
Devuelve el caso que mas se acerca al periodo de analisis
"""
function get_base_case(fecha::DateTime)
    root = joinpath(@__DIR__, "..", "cases")

    # TODO ver escenarios bases, ya que puede modificar la operación
    # ejemplo el verano pico es excesivo para dias por fuera del maximo historico
    # de momento todos los casos son iguales
    
    # selecciona escenario por año
    mes  = parse(Int, Dates.format(fecha, "mm"))
    año = parse(Int, Dates.format(fecha, "yy"))
    basename = if 4 < mes < 9
        "inv$(año)"
    else
        "inv$(año)" # TODO de momento siempre el mismo caso
        # "ver$(año)$(año+1)"
    end

    casos_base = Dict(
        "verano" => Dict(
            "valle" => "$(root)/$(basename)pi.sav",
            "resto" => "$(root)/$(basename)pi.sav",
            "pico"  => "$(root)/$(basename)pi.sav",
        ),    
        "invierno" => Dict(
            "valle" => "$(root)/$(basename)pi.sav",
            "resto" => "$(root)/$(basename)pi.sav",
            "pico"  => "$(root)/$(basename)pi.sav",
        ),
    )

    periodo = (4 < month(fecha) < 9) ? "invierno" : "verano"
    escenario = if 6 < hour(fecha) <= 18
        "resto"
    elseif 18 < hour(fecha) <= 24
        "pico"
    else
        "valle"
    end

    # open the case in psse
    filename = casos_base[periodo][escenario]
    if !isfile(filename)
        error("No existe el caso base para $(Date(fecha)): $filename")
    end

    psspy.psseinit()
    ierr = psspy.case(filename)
    if ierr != 0
        msg = get(Dict(
            1 => "SFILE is blank.",
            2 => "error reading from SFILE, not found: $filename.",
            3 => "error opening SFILE, not found: $filename.",
            4 => "prerequisite requirements for API case are not met.",
        ), ierr, "psspy.case devolvió ierr=$ierr para $filename")
        error(msg)
    end

    psspy.case_title_data(
        uppercase("$periodo $escenario"), 
        Dates.format(fecha, "yyyy-mm-dd HH:MM")
    )

    # parse to pm
    data = build_pm_data()
    merge_zi_connected_buses!(data)
    correct_pv_bus_type!(data)
    
    # set reference for rebuilding
    data["base_case"] = filename
    data["datetime"]  = fecha
        
    return data
end


"""
Devuelve el caso que mas se acerca al periodo de analisis
"""
function get_base_case(programacion::Dict, hora::Time)
    date_string = programacion["FECHA_REVISTA"][1, "FECHA"]
    parsed_date = Date(date_string, dateformat"dd/mm/yyyy") + hora
    return get_base_case(parsed_date)
end


"""
A partir de un caso base convierte los datos a PM.
Util para hacer secuencias de tiempo
"""
function prepare_pm_case(filename::String, fecha::DateTime)
    psspy.psseinit()
    psspy.case(filename)

    # parse to pm
    data = build_pm_data()
    merge_zi_connected_buses!(data)
    correct_pv_bus_type!(data)
    
    # set reference for rebuilding
    data["base_case"] = filename
    data["datetime"]  = fecha

    return data
end


function _fix_salto_grande_dispach!(source_ids, data, programacion)
    # Las maquinas vienen representadas en dos palieres
    # SGDEHIAR indica las maquinas prendidas en MAQHID_DESPACHADAS
    # SGDEHIAR Y SGDEHIUR indica los despachos de las maquinas

    hora_str = pd_hour_str(data["datetime"])
    sgde = programacion["MAQHID_DESPACHADAS"][!, "CENTRAL"] .== "SGDEHIAR"
    n_maq_col = programacion["MAQHID_DESPACHADAS"][sgde, hora_str]

    sgdehiar = programacion["VALORES_GENERADORES"][!, "GRUPO"] .== "SGDEHIAR"
    sgdehiur = programacion["VALORES_GENERADORES"][!, "GRUPO"] .== "SGDEHIUR"

    p_ar_col = programacion["VALORES_GENERADORES"][sgdehiar, hora_str]
    p_ur_col = programacion["VALORES_GENERADORES"][sgdehiur, hora_str]

    if isempty(n_maq_col) || isempty(p_ar_col) || isempty(p_ur_col)
        @warn "Salto Grande: faltan datos en la PD ($hora_str), se mantiene el orden de máquinas"
        return source_ids
    end

    n_maquinas = n_maq_col[1]
    p_ar = p_ar_col[1]
    p_ur = p_ur_col[1]

    if n_maquinas <= 0
        return source_ids
    end

    p = p_ar + p_ur
    p_unit = p / n_maquinas

    if p_unit <= 0
        return source_ids
    end
    
    # se ponen maquinas de argentina a prender
    index = 1
    maq_prendidas = 0
    new_source_ids = []
    while p_ar > 0 && maq_prendidas < 7 && index <= length(source_ids)
        push!(new_source_ids, source_ids[index])
        index += 1
        maq_prendidas += 1
        p_ar -= p_unit
    end

    # se ponen maquinas de uruguay a prender
    index = 8
    maq_prendidas = length(new_source_ids)
    while p_ur > 0 && maq_prendidas < n_maquinas && index <= min(14, length(source_ids))
        push!(new_source_ids, source_ids[index])
        index += 1
        maq_prendidas += 1
        p_ur -= p_unit
    end

    
    # se ponen el resto de las maquinas al final
    for source_id in source_ids
        if !(source_id in new_source_ids)
            push!(new_source_ids, source_id)
        end
    end
    
    return new_source_ids             
end


"""
Toma la programacion diaria y mapeo los valores de generadores al caso
"""
function map_generators_to_case!(data, programacion)
    config = get_configuration_data()
    hora_str = pd_hour_str(data["datetime"])

    # Mapeo generadores
    source2index = Dict(gen["source_id"][2:end] => i for (i, gen) in data["gen"])
    for (i, gen) in data["gen"]
        gen["nemo"] = ""
    end
    
    # Prendo maquinas hidro
    for (nemo, n_maquinas) in programacion["MAQHID_DESPACHADAS"][!, ["CENTRAL", hora_str]] |> eachrow
        source_ids = get(config["maqhid"], nemo, nothing)
        
        if source_ids === nothing
            @info "máquina hidro $nemo no encontrada"
            continue
        end

        # ajustes por topologia
        if nemo == "SGDEHIAR"
            source_ids = _fix_salto_grande_dispach!(source_ids, data, programacion)
        end
        
        maq_prendidas = 0
        for source_id in source_ids
            idx = get(source2index, source_id, nothing)
            if idx === nothing
                @warn "máquina hidro $nemo: generador $source_id no existe en el caso"
                continue
            end

            if maq_prendidas < n_maquinas
                data["gen"][idx]["gen_status"] = 1
                maq_prendidas += 1
                
                # fuerzo que sea barra del tipo 2
                bus_i = data["gen"][idx]["gen_bus"]
                bus_type = data["bus"]["$bus_i"]["bus_type"]                
                data["bus"]["$bus_i"]["bus_type"] = max(2, bus_type)            
            else
                data["gen"][idx]["gen_status"] = 0
            end
        end
    end


    # Coloco valores de generacion
    for (nemo, p_des) in programacion["VALORES_GENERADORES"][!, ["GRUPO", hora_str]] |> eachrow    
        source_ids = get(config["valores_generadores"], nemo, nothing)
        
        if source_ids === nothing
            if p_des > 0
                @info "máquina $nemo ($p_des MW) no encontrada"
            end
            continue
        end

        # if nemo == "ACAJTV"
        #     _fix_agua_del_cajon_topology(data, programacion)
        # end
        
        # generadores del grupo que existen en el caso
        indices = String[]
        for source_id in source_ids
            idx = get(source2index, source_id, nothing)
            if idx === nothing
                @warn "máquina $nemo: generador $source_id no existe en el caso"
                continue
            end
            push!(indices, idx)
        end

        if isempty(indices)
            p_des != 0 && @warn "máquina $nemo ($p_des MW) sin generadores en el caso"
            continue
        end

        es_hidro = false
        maquinas_despachadas = 0
        for idx in indices
            bus_i = data["gen"][idx]["gen_bus"]
            bus = data["bus"]["$bus_i"]
            es_hidro |= bus["owner"] == 6 || bus["owner"] == 901
            maquinas_despachadas += data["gen"][idx]["gen_status"]
        end
        # es_hidro && @info "$nemo tiene $maquinas_despachadas máquinas despachadas"

        for idx in indices
            bus_i = data["gen"][idx]["gen_bus"]
            bus = data["bus"]["$bus_i"]
            data["gen"]["$idx"]["nemo"] = nemo
            if p_des == 0
                data["gen"]["$idx"]["gen_status"] = 0
                data["gen"]["$idx"]["pg_des"] = 0
            else
                if es_hidro && (maquinas_despachadas > 0)   
                    data["gen"]["$idx"]["pg_des"] = p_des / maquinas_despachadas / data["baseMVA"]
                else                
                    data["gen"]["$idx"]["gen_status"] = 1
                    data["gen"]["$idx"]["pg_des"] = p_des / length(indices) / data["baseMVA"]
                    bus_type = data["bus"]["$bus_i"]["bus_type"]
                    data["bus"]["$bus_i"]["bus_type"] = max(2, bus_type)
                end
            end
        end
    end

    # acota pg_des a los limites de los generadores en servicio
    for (i, gen) in data["gen"]
        !haskey(gen, "pg_des") && continue
        gen["gen_status"] == 0 && continue
        pg_max = gen["pmax"]
        pg_min = gen["pmin"]
        pg_des = gen["pg_des"]
        source_id = gen["source_id"][2:end]
        if pg_des > pg_max
            @warn "Generator $i - $source_id with pg_des ($pg_des) out of bounds, setting to pmax $(pg_max)"
            gen["pg_des"] = pg_max
        elseif pg_des < pg_min
            @warn "Generator $i - $source_id with pg_des ($pg_des) out of bounds, setting to pmin $(pg_min)"
            gen["pg_des"] = pg_min
        end
    end
end

"""
Mapea los datos a la entrada flows, para poder tener mas control
sobre interfaces y limites inter-areas que involucren mas de una linea.
"""
function map_flows_to_case!(data, programacion)
    baseMVA = data["baseMVA"]
    config = get_configuration_data()
    hora_str = pd_hour_str(data["datetime"])
    
    flujo_programado = Dict{Any, Float64}()
    datos_interconexiones = programacion["INTERCONEXIONES"][!, ["NODO1", "NODO2", hora_str]]
    for (nodo1, nodo2, valor) in datos_interconexiones |> eachrow                
        flujo_programado[[nodo1, nodo2]] = valor
        flujo_programado[[nodo2, nodo1]] = -valor
    end
    
    source2index = Dict(brn["source_id"][2:end] => i for (i, brn) in data["branch"])
    data["flows"] = Dict{String, Any}()
    
    flow_idx = 1
    for (name, dato_intercambio) in config["intercambios"]        
        indices = []         
        for source_id in dato_intercambio["PSSE"]

            idx = get(source2index, source_id[2:end], nothing)
            if idx === nothing
                indices = []
                break
            end
            
            brn = data["branch"][idx]
            f_bus = brn["f_bus"]
            t_bus = brn["t_bus"]

            f_buses = data["bus"][string(f_bus)]["source_id"][2:end]
            t_buses = data["bus"][string(t_bus)]["source_id"][2:end]

            if f_bus in f_buses
                push!(indices, (parse(Int, idx), f_bus, t_bus))
            else
                push!(indices, (parse(Int, idx), t_bus, f_bus))
            end
        end

        if length(indices) == 0
            @warn "intercambio $name omitido por no encontrar lineas en el caso"
            continue            
        end
        
        p_des = 0.0
        skip = false   
        for interconexion in dato_intercambio["PD"]
            val = get(flujo_programado, interconexion, nothing)
            if val === nothing
                skip = true
                break
            else
                p_des += val / baseMVA
            end
        end

        if skip
            @warn "intercambio $name omitido por no encontrarlo en programación diaria"
            continue
        end
        
        data["flows"][string(flow_idx)] = Dict(
            "index" => flow_idx,
            "branches" => indices,
            "p_des" => p_des,
            "name" => name,
        )
        flow_idx += 1
    end
end


"""
Limites rigidos para las variables
"""
function map_bounds_to_case!(data, programacion)
    baseMVA = data["baseMVA"]
    config = get_configuration_data()
    limites = config["limites"]

    source2idx = Dict(
        "load" => Dict(x["source_id"] => i for (i, x) in data["load"]),
        "gen"  => Dict(x["source_id"] => i for (i, x) in data["gen"]),
        "bus"  => Dict(x["source_id"] => i for (i, x) in data["bus"]),
        "branch"  => Dict(x["source_id"] => i for (i, x) in data["branch"]),
    )

    for (name, limite) in limites
        component = limite["component"]
        if !haskey(source2idx, component)
            error("limites.json: '$name' tiene component='$component', debe ser uno de $(collect(keys(source2idx)))")
        end

        index = get(source2idx[component], limite["source_id"], nothing)
        if index === nothing
            @warn "Limite no aplicado a $(limite["source_id"])"
            continue
        end

        for (k, v) in limite
            k in ["source_id", "component"] && continue
            data[component][index][k] = v
        end        
    end
end


"""
Mapea datos de demandas globales
"""
function map_summary_to_case!(data, programacion)
    baseMVA = data["baseMVA"]
    hora_str = pd_hour_str(data["datetime"])
    
    config = get_configuration_data()
    balance = config["balance"]
    rge2areas = balance["RGE"]
    
    df = programacion["BALANCE"]
    df = filter(row -> row.VARIABLE == "Demanda Neta", df)
    
    
    data["area_totals"] = Dict{String, Any}()
    for (i, row) in eachrow(df) |> enumerate
        areas = get(rge2areas, row["RGE"], nothing)
        if areas === nothing
            @warn "región $(row["RGE"]) de la PD no está en balance.json, se omite su demanda neta"
            continue
        end
        data["area_totals"][string(i)] = Dict(
            "areas" => areas,
            "pd" => row[hora_str] / baseMVA
        )
    end
end


# """
# Escala la demanda para que el caso cierre
# """
# function map_loads_to_case!(data, programacion)
#     config = get_configuration_data()
#     hora_str = hora_str = "H" * lpad(hour(data["datetime"]), 1, '0')
    
#     # obtengo programacion de demanda
#     balance = programacion["BALANCE"]
#     p_objetivo = filter(row -> row.VARIABLE == "Demanda Neta", balance)[!, ["RGE", hora_str]]
#     p_objetivo[!, hora_str] /= data["baseMVA"]
#     p_objetivo = p_objetivo |> eachrow |> Dict

#     # mapeo demandas a cada region electrica    
#     area2rge = Dict(area => rge for (rge, areas) in config["balance"]["RGE"] for area in areas)
#     loads_in_rge = Dict(rge => [] for rge in unique(values(area2rge)))
#     source_id2load = Dict()
#     for (i, load) in data["load"]
#         load["status"] == 0 && continue

#         bus_i = load["load_bus"]
#         bus = data["bus"]["$bus_i"]
#         area = bus["area"]

#         # referencia para poder agrupar demandas
#         if haskey(area2rge, area)
#             rge = area2rge[area]
#             push!(loads_in_rge[rge], i)
#         end

#         # referencia para trabajar sobre demandas particulares
#         source_id2load[load["source_id"][2:end]] = load
#     end

#     # calculo los totales y coeficientes
#     for (rge, loads) in loads_in_rge
        
#         # tipo de demandas
#         in_service_loads = [data["load"][i] for i in loads if data["load"][i]["status"] == 1]
#         p_escalable = sum(load["pd"] for load in in_service_loads if load["scalable"])
#         p_no_escalable = sum(load["pd"] for load in in_service_loads if !load["scalable"])

#         # factor de ajuste
#         factor = (p_objetivo[rge] - p_no_escalable) / (p_escalable)
#         @info "Se corrige demanda en $rge en un $(round(factor * 100)) % - Objetivo: $(round(p_objetivo[rge] * 100)) MW"
        
#         # correcciones en casos border
#         if factor < 0 && rge == "PAT"
#             cubas_aluar_pat = [
#                 [268, "1 "],
#                 [269, "1 "],
#                 [217, "1 "],
#                 [193, "1 "],
#                 ]
#                 p_cortada = 0
#                 for id in cubas_aluar_pat                    
#                     load = source_id2load[id]
#                     p_load = load["pd"]
#                     p_cortada += p_load
#                     factor = (p_objetivo[rge] - (p_no_escalable - p_cortada)) / (p_escalable)

#                 idx = load["index"]
#                 data["load"]["$idx"]["status"] = 0
                
#                 @info "Se apaga una cuba de aluar ($id) por $(round(p_load * 100, digits=0)) MW"
#                 if factor > 0
#                     break
#                 end
#             end
#         end

#         # aplico factor de ajuste
#         nueva_demanda = 0
#         for load in in_service_loads
#             load["status"] == 0 && continue
#             !load["scalable"] && continue

#             idx = load["index"]
           
#             data["load"]["$idx"]["pd"] = data["load"]["$idx"]["pd"] * factor
#             data["load"]["$idx"]["qd"] = data["load"]["$idx"]["qd"] * factor
#         end        
#     end
# end


# """
# Genera una entrada en el data dict de PowerModels
# "1" => {indices = [1, 2, 3], p_des = 1.0, name = name}
# """
# function map_desired_interchanges!(data, programacion)
#     baseMVA = data["baseMVA"]
#     config = get_configuration_data()
#     hora_str = hora_str = "H" * lpad(hour(data["datetime"]), 1, '0')

#     intercambios_programados = Dict()
#     for (n1, n2, p) in programacion["INTERCONEXIONES"][!, ["NODO1", "NODO2", hora_str]] |> eachrow        
#         intercambios_programados[[n1, n2]] =  p
#         intercambios_programados[[n2, n1]] = -p
#     end
    
#     mapstring2branch = Dict(br["source_id"] => i for (i, br) in data["branch"])
#     data["interchange"] = Dict{String, Any}()
#     for (i, (name, intercambios)) in enumerate(config["intercambios"])
#         branches = [mapstring2branch[x] for x in intercambios["PSSE"]]
        
#         desired = 0
#         for intercambio in intercambios["PD"]
#             desired += intercambios_programados[intercambio] / baseMVA
#         end
        
#         data["interchange"][string(i)] = Dict(
#             "branches" => branches,
#             "p_desired" => desired,
#             "name" => name
#         )
            
#     end
# end
