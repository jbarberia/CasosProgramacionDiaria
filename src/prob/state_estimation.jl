

function run_state_estimation(file, model_constructor, optimizer; kwargs...)
    return solve_model(
        file,
        model_constructor,
        optimizer,
        build_state_estimation;
        multinetwork=false,
        ref_extensions=[ref_add_area_info!],
        kwargs...)    
end


function build_state_estimation(pm::AbstractPowerModel)    
    variable_bus_voltage(pm, bounded=true)
    variable_gen_power(pm, bounded=true)    
    variable_load_power(pm, bounded=true)    
    variable_branch_power(pm, bounded=false)
    variable_dcline_power(pm, bounded=false)            

    constraint_model_voltage(pm)

    for (i, bus) in ref(pm, :ref_buses)
        @assert bus["bus_type"] == 3
        constraint_theta_ref(pm, i)        
    end

    # demandas: traslados entre barras (grupo_balance en limites.json)
    constraint_load_balance_groups(pm)

    # factor de potencia fijo salvo interconexiones y cargas ficticias (fp_libre en limites.json)
    for (i, load) in ref(pm, :load)
        get(load, "fp_libre", false) && continue
        constraint_fixed_power_factor(pm, i)
    end

    # balance de potencia
    for (i, bus) in ref(pm, :bus)        
        constraint_power_balance_with_variable_demand(pm, i)
    end

    # flujo de potencia
    for (i, brn) in ref(pm, :branch)        
        constraint_ohms_y_from(pm, i)
        constraint_ohms_y_to(pm, i)
        constraint_voltage_angle_difference(pm, i)

        # límite térmico en S de los trafos marcados por set_branch_limits! (limites.json)
        if get(brn, "limite_termico", false)
            constraint_thermal_limit_from(pm, i)
            constraint_thermal_limit_to(pm, i)
        end
    end

    # flujo de lineas HVDC
    for (i, dcline) in ref(pm, :dcline)
        constraint_dcline_setpoint_active(pm, i)
        
        f_bus = ref(pm, :bus)[dcline["f_bus"]]
        if f_bus["bus_type"] == 1
            constraint_voltage_magnitude_setpoint(pm, f_bus["index"])
        end

        t_bus = ref(pm, :bus)[dcline["t_bus"]]
        if t_bus["bus_type"] == 1
            constraint_voltage_magnitude_setpoint(pm, t_bus["index"])
        end
    end
    
    # objetivo: mínimos cuadrados ponderados. Se divide por la cantidad de mediciones: el óptimo es el mismo, pero la tolerancia
    # absoluta de Ipopt (`tol`) queda relativa al tamaño del problema. Sin esto J vale
    # 1000-2000 y Ipopt gasta más de 100 iteraciones bajando la infactibilidad dual con el
    # objetivo ya a menos de 0.1 % del final. `measurement_report` informa J sin escalar.
    n_mediciones = max(length(ref(pm, :measurements)), 1)
    JuMP.@objective(pm.model, Min, objective_wls(pm) / n_mediciones)
end
