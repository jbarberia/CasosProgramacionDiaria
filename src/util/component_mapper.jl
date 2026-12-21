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
Obtiene el mapeo manual de componentes de la PD hacia el caso de PSSE.

Si está definida la variable de entorno `CPD_PESOS`, los pesos se leen de ese archivo en
lugar de `src/config/pesos.json`. La usa la calibración (`test/calibracion/calibrar_pesos.jl`)
para probar pesos sin tocar la configuración.
"""
function get_configuration_data()
    root = joinpath(@__DIR__, "..", "config")
    ruta(archivo) = archivo == "pesos" && !isempty(get(ENV, "CPD_PESOS", "")) ?
        ENV["CPD_PESOS"] : "$root/$archivo.json"

    archivos = [
        "maqhid",
        "valores_generadores",
        "balance",
        "intercambios",
        "limites",
        "pesos",
        "flujo_monitoreado",
    ]

    config_data = Dict{String, Any}()

    for archivo in archivos
        config_data[archivo] = open(ruta(archivo)) do io
            data = JSON3.read(io, Dict{String, Any})
            # las claves que empiezan con "_" son notas o entradas desactivadas
            filter!(((k, _),) -> !startswith(k, "_"), data)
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
            "valle" => "$(root)/$(basename)va.sav",
            "resto" => "$(root)/$(basename)pi.sav",
            "pico"  => "$(root)/$(basename)pi.sav",
        ),    
        "invierno" => Dict(
            "valle" => "$(root)/$(basename)va.sav",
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

    _abrir_caso(filename)
    psspy.case_title_data(
        uppercase("$periodo $escenario"), 
        Dates.format(fecha, "yyyy-mm-dd HH:MM")
    )
    return _caso_a_pm(filename, fecha)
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
    _abrir_caso(filename)
    return _caso_a_pm(filename, fecha)
end


"Abre el caso en PSSE; falla con un mensaje claro si `psspy.case` devuelve error."
function _abrir_caso(filename)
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
end


"Convierte el caso abierto en PSSE a PowerModels y guarda la referencia al caso base."
function _caso_a_pm(filename, fecha)
    data = build_pm_data()
    merge_zi_connected_buses!(data)
    correct_pv_bus_type!(data)

    # referencia para reconstruir el caso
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
# owners de PSSE de las barras de generadores hidráulicos: reparten el despacho entre
# las máquinas ya en servicio en lugar de poner en servicio todo el grupo
const OWNERS_HIDRO = [6, 901]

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
            es_hidro |= bus["owner"] in OWNERS_HIDRO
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

"Generación programada (MW) de una lista de nemos. `nothing` si alguno no está en la PD."
function _generacion_programada(programacion, nemos, hora_str)
    valores = programacion["VALORES_GENERADORES"]
    total = 0.0
    for nemo in nemos
        filas = valores.GRUPO .== nemo
        any(filas) || return nothing
        total += sum(valores[filas, hora_str])
    end
    return total
end


"""
    _tabla_interconexiones(programacion, horas)

Flujo de cada par de nodos de `INTERCONEXIONES` en las columnas `horas` (p.ej. `["H14"]`),
en MW, en los dos sentidos: `[nodo2, nodo1]` lleva el flujo con el signo cambiado.
"""
function _tabla_interconexiones(programacion, horas)
    tabla = Dict{Vector{String},Vector{Float64}}()
    inter = programacion["INTERCONEXIONES"]
    for fila in eachrow(inter)
        valor = Float64[coalesce(fila[h], NaN) for h in horas]
        tabla[[string(fila.NODO1), string(fila.NODO2)]] = valor
        tabla[[string(fila.NODO2), string(fila.NODO1)]] = -valor
    end
    return tabla
end


"""
    _flujo_programado(tabla, programacion, corredor, horas)

Flujo programado (MW) de un corredor de intercambios.json en las columnas `horas`: suma de
sus pares de la PD menos los generadores de `RESTAR_GENERACION`. `nothing` si falta un par
o un generador en la PD.
"""
function _flujo_programado(tabla, programacion, corredor, horas)
    total = zeros(length(horas))
    for par in corredor["PD"]
        valor = get(tabla, String.(par), nothing)
        valor === nothing && return nothing
        total .+= valor
    end
    nemos = get(corredor, "RESTAR_GENERACION", [])
    if !isempty(nemos)
        for (k, h) in enumerate(horas)
            generacion = _generacion_programada(programacion, nemos, h)
            generacion === nothing && return nothing
            total[k] -= generacion
        end
    end
    return total
end


"""
Mapea los datos a la entrada flows, para poder tener mas control
sobre interfaces y limites inter-areas que involucren mas de una linea.

`RESTAR_GENERACION` (opcional, en intercambios.json) descuenta del flujo programado los
nemos que la PD inyecta en el nodo de envío y que en el caso están detrás del corredor.
"""
function map_flows_to_case!(data, programacion)
    baseMVA = data["baseMVA"]
    config = get_configuration_data()
    hora_str = pd_hour_str(data["datetime"])
    
    tabla = _tabla_interconexiones(programacion, [hora_str])
    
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
        
        flujo = _flujo_programado(tabla, programacion, dato_intercambio, [hora_str])
        if flujo === nothing
            @warn "intercambio $name omitido: falta en la programación diaria un par o un generador de RESTAR_GENERACION"
            continue
        end
        p_des = flujo[1] / baseMVA
        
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
Consumo incluido en la demanda neta de una región que se mide aparte (p.ej. Aluar en PAT),
en MW: flujos de `INTERCONEXIONES` más generación de `VALORES_GENERADORES`, según la
sección `RESTAR` de balance.json. `nothing` si falta algún dato en la PD.
"""
function _demanda_a_restar(resta, programacion, hora_str)
    total = _generacion_programada(programacion, get(resta, "VALORES_GENERADORES", []), hora_str)
    total === nothing && return nothing

    inter = programacion["INTERCONEXIONES"]
    for (nodo1, nodo2) in get(resta, "INTERCONEXIONES", [])
        directo = (inter.NODO1 .== nodo1) .& (inter.NODO2 .== nodo2)
        inverso = (inter.NODO1 .== nodo2) .& (inter.NODO2 .== nodo1)
        any(directo) || any(inverso) || return nothing
        total += sum(inter[directo, hora_str]) - sum(inter[inverso, hora_str])
    end
    return total
end


"""
Mapea datos de demandas globales. Descuenta de cada región lo indicado en la sección
`RESTAR` de balance.json.
"""
function map_summary_to_case!(data, programacion)
    baseMVA = data["baseMVA"]
    hora_str = pd_hour_str(data["datetime"])
    
    config = get_configuration_data()
    balance = config["balance"]
    rge2areas = balance["RGE"]
    restar = get(balance, "RESTAR", Dict())
    
    df = programacion["BALANCE"]
    df = filter(row -> row.VARIABLE == "Demanda Neta", df)
    
    
    data["area_totals"] = Dict{String, Any}()
    for (i, row) in eachrow(df) |> enumerate
        areas = get(rge2areas, row["RGE"], nothing)
        if areas === nothing
            @warn "región $(row["RGE"]) de la PD no está en balance.json, se omite su demanda neta"
            continue
        end
        resta = _demanda_a_restar(get(restar, row["RGE"], Dict()), programacion, hora_str)
        if resta === nothing
            @warn "región $(row["RGE"]): falta en la PD un dato de RESTAR, se omite su demanda neta"
            continue
        end
        data["area_totals"][string(i)] = Dict(
            "nombre" => string(row["RGE"]),
            "areas" => areas,
            "pd" => (row[hora_str] - resta) / baseMVA
        )
    end
end
