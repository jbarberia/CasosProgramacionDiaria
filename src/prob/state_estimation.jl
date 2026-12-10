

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
    
    # objetivos
    objective_1 = objective_measurement_quadratic_loss(pm)    
    objective_2 = objective_area_quadratic_loss(pm)
    penalty_1 = objective_transformer_GBA(pm)

    JuMP.@objective(
        pm.model, 
        Min,
        objective_1 +
        objective_2 +
        + 1e-1 * penalty_1         
    )
end
