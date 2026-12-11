


"""
Setea limites de tensión en barras

+ 3 % - 5 % para 500 kV
+10 % -10 % para 220 kV
+20 % -20 % para 132 kV
+20 % -20 % para el resto
"""
function set_voltage_bounds!(data::Dict{String, Any})
    for (i, bus) in data["bus"]
        base_kv = bus["base_kv"]
    
        if base_kv >= 500
            bus["vmax"] = 1.03
            bus["vmin"] = 0.95
        elseif base_kv >= 220
            bus["vmax"] = 1.10
            bus["vmin"] = 0.90
        elseif base_kv >= 132
            bus["vmax"] = 1.10
            bus["vmin"] = 0.80
        else
            bus["vmax"] = 1.20
            bus["vmin"] = 0.80
        end
    end

    # Solo generadores en servicio: una máquina apagada (p.ej. en 0,4 kV aguas abajo de Goya)
    # fijaba un piso de 0,90 que limitaba la carga de toda la cadena radial.
    for (i, gen) in data["gen"]
        gen["gen_status"] == 0 && continue
        gen_bus = gen["gen_bus"]
        data["bus"][string(gen_bus)]["vmax"] = 1.10
        data["bus"][string(gen_bus)]["vmin"] = 0.90
    end
end


"Pone valores iniciales"
function set_start_values!(data::Dict{String, Any})
for (i,bus) in data["bus"]
        bus["va_start"] = bus["va"]
        bus["vm_start"] = bus["vm"]
    end

    for (i,gen) in data["gen"]
        gen["pg_start"] = gen["pg"]
        gen["qg_start"] = gen["qg"]
    end
    
    for (i,load) in data["load"]
        load["pd_start"] = load["pd"]
        load["qd_start"] = load["qd"]
    end

    flows = calc_branch_flow_ac(data)["branch"]    
    for (i, brn) in data["branch"]
        brn["tm_start"] = brn["tap"]        
        brn["tm_min"] = !haskey(brn, "tm_min") ? brn["tap"] : brn["tm_min"] # brn["tap"] * 0.97
        brn["tm_max"] = !haskey(brn, "tm_max") ? brn["tap"] : brn["tm_max"] # brn["tap"] * 1.03

        brn["pf_start"] = flows[i]["pf"]
        brn["pt_start"] = flows[i]["pt"]
        brn["qf_start"] = flows[i]["qf"]
        brn["qt_start"] = flows[i]["qt"]
    end

    for (i, shunt) in data["shunt"]
        shunt["bs_start"] = shunt["bs"]
        shunt["bs_min"] = !haskey(shunt, "bs_min") ? shunt["bs"] : shunt["bs_min"]
        shunt["bs_max"] = !haskey(shunt, "bs_max") ? shunt["bs"] : shunt["bs_max"]
        
        if get(shunt, "mode", 0) == 0
            shunt["bs_min"] = shunt["bs"]
            shunt["bs_max"] = shunt["bs"]
        end        
    end
end


# owners de PSSE de las cargas (ver set_load_bounds!)
const CARGAS_FIJAS = [3, 4, 5, 6, 7, 8, 9, 12, 14]   # servicios auxiliares
const CARGAS_NO_NEGATIVAS = [1, 2, 901]              # residencial / industrial


"""
Límites por defecto de las demandas según su dueño (owner de la carga en PSSE):
- servicios auxiliares (`CARGAS_FIJAS`): fijas en su valor base;
- residencial / industrial (`CARGAS_NO_NEGATIVAS`): no bajan de 0, o de su valor base
  si es negativo (p.ej. generación modelada como carga).

No modifica las cargas que ya tienen `pd_min` (límites explícitos de
limites.json aplicados con `map_bounds_to_case!`): lo explícito tiene prioridad.
"""
function set_load_bounds!(data::Dict{String, Any})
    for (i, load) in data["load"]
        haskey(load, "pd_min") && continue

        # Servicios auxiliares fijos
        if get(load, "load_owner", 0) in CARGAS_FIJAS
            load["pd_min"] = load["pd"]
            load["pd_max"] = load["pd"]
            load["qd_min"] = load["qd"]
            load["qd_max"] = load["qd"]
        end

        # Demanda residencial / industrial: no baja de 0 (o de su valor base si es negativa,
        # p.ej. generación modelada como carga)
        if get(load, "load_owner", 0) in CARGAS_NO_NEGATIVAS
            load["pd_min"] = min(0.0, load["pd"])
        end
    end
end


"""
    set_branch_limits!(data)

Marca con `limite_termico = true` las ramas de `src/config/flujo_monitoreado.json`. El
estimador les impone `p² + q² ≤ rate_a²` (ver `build_state_estimation`), con `rate_a` el
RATEA del caso (en pu), opcionalmente escalado por `factor` en la entrada.

Cada entrada es un grupo de ramas: `source_id` lista los `source_id` completos de
PSSE2PowerModels (en los T3, con el número de devanado al final).
Avisa si una rama no está en el caso o no tiene RATEA.
"""
function set_branch_limits!(data::Dict{String, Any})
    monitoreo = get_configuration_data()["flujo_monitoreado"]
    por_source_id = Dict(branch["source_id"] => branch for (_, branch) in data["branch"])

    marcados = 0
    for (nombre, entrada) in sort(collect(monitoreo), by = first)
        startswith(nombre, "_") && continue
        factor = get(entrada, "factor", 1.0)

        for id in entrada["source_id"]
            branch = get(por_source_id, id, nothing)
            if branch === nothing
                @warn "flujo_monitoreado $nombre: la rama $id no está en el caso"
                continue
            end
            branch["br_status"] == 0 && continue
            rate = get(branch, "rate_a", 0.0)
            if !(rate > 0) || !isfinite(rate)
                @warn "flujo_monitoreado $nombre: la rama $id no tiene RATEA en el caso, queda sin límite"
                continue
            end
            branch["rate_a"] = rate * factor
            branch["limite_termico"] = true
            marcados += 1
        end
    end
    @info "flujo_monitoreado: $marcados ramas con límite térmico"
    return marcados
end



"""
Verifica que el último flujo de carga de PSSE haya convergido.
Si no, guarda el caso en `debug.sav` y lanza un error con el código de PSSE.
"""
function _verificar_flujo_psse(etapa::AbstractString)
    codigo = psspy.solved()
    if codigo != 0
        psspy.save("debug.sav")
        error("Flujo de carga de PSSE no convergió en '$etapa' (psspy.solved() = $codigo). Caso guardado en $(abspath("debug.sav"))")
    end
end


"pf con taps y shunt moviles"
function _flujo_de_carga_con_controles()
    # opciones para hacer robusto el cambio de topes
    psspy.solution_parameters_4(
        intgar2=100,
        intgar4=5,
        realar13=0.8, 
        realar14=0.01
    )
    psspy.rsol()
    psspy.fnsl(options1=0, options5=0)  # locked
    psspy.fnsl(options1=0, options5=1)  # locked + shunt
    _verificar_flujo_psse("flujo inicial")

    psspy.save("previo.sav")
    
    pasos = [
        (;options1=0, options5=0, options7=0),  # locked
        (;options1=0, options5=1, options7=0),  # locked + shunt
        (;options1=1, options5=0, options7=0),  # stepping
        (;options1=1, options5=0, options7=0),  # stepping
        (;options1=1, options5=0, options7=0),  # stepping
        (;options1=0, options5=1, options7=0),  # locked + shunt
        (;options1=1, options5=0, options7=0),  # stepping
        (;options1=1, options5=1, options7=0),  # stepping + shunt
        (;options1=0, options5=0, options7=0),  # locked
    ]

    for (i, paso) in enumerate(pasos)
        ierr = psspy.fnsl(;paso...)        
        if psspy.solved() != 0
            psspy.rsol()
            psspy.fnsl(options1=0, options5=0, options7=0)  # locked
        end
    end

    if !(psspy.solved() in [0, 10, 11, 12])
        psspy.save("debug.sav")
    end

    psspy.fnsl(options1=0, options5=0, options7=0)  # locked
    _verificar_flujo_psse("flujo final")
end

"Devuelve el control conjunto en ezeiza"
function _compensadores_ezeiza()
    ierr, vm_ez = psspy.busdat(3000, "PU")
    
    # COMPENSADORES
    psspy.plant_chng_4(3651,0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3652,0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3653,0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3654,0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3655,0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3656,0, intgar1=3000, realar1=vm_ez)

    # GENELBA
    psspy.plant_chng_4(3641, 0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3642, 0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3643, 0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3647, 0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3658, 0, intgar1=3000, realar1=vm_ez)
    psspy.plant_chng_4(3690, 0, intgar1=3000, realar1=vm_ez)
end

"""
Exporta el caso a PSSE.
Arma ajustes basicos de control que se podrian perder en el caso.
"""
function export_case(data, filename)
    base_case = data["base_case"]
    psspy.case(base_case)
    psspy.progress_output(6)
    build_psse_data(data)
    psspy.progress_output(1)
    
    _compensadores_ezeiza()
    _flujo_de_carga_con_controles()

    psspy.save(filename)
end
