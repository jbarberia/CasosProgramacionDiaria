using XLSX


""
function prepare_case!(data, prog)
    map_generators_to_case!(data, prog)
    set_voltage_bounds!(data)   # después del mapeo: solo las máquinas que quedan en servicio
    map_flows_to_case!(data, prog)
    map_bounds_to_case!(data, prog)
    map_summary_to_case!(data, prog)
    set_load_bounds!(data)
    set_branch_limits!(data)
    build_measurements!(data)
end


"""
Verifica la solución final (tras la corrección de tensión).
Ipopt relaja las cotas en ~1e-8 (`bound_relax_factor`), por eso se compara con tolerancia.
"""
function test_solution(data, results; tol=1e-6)
    # verify if is solved
    @test results["termination_status"] in (LOCALLY_SOLVED, OPTIMAL)
    @test results["primal_status"] == FEASIBLE_POINT
    
    # verify quality of solution
    solution = results["solution"]
    
    for (i, sol_bus) in solution["bus"]
        vm = sol_bus["vm"]
        @test vm <= data["bus"][i]["vmax"] + tol
        @test vm >= data["bus"][i]["vmin"] - tol
    end
    
    for (i, sol_gen) in solution["gen"]        
        pg = sol_gen["pg"]
        qg = sol_gen["qg"]
        @test pg <= data["gen"][i]["pmax"] + tol
        @test pg >= data["gen"][i]["pmin"] - tol

        if haskey(data["gen"][i], "pg_des")
            pg_des = data["gen"][i]["pg_des"]
            rel_error = pg / pg_des - 1
            rel_error *= 100
            source_id = data["gen"][i]["source_id"][2:end]
            
            rel_error > 100 && @show source_id, rel_error, (pg, pg_des)
        end

    end
end


function export_summary(data, filename)
    baseMVA = data["baseMVA"]

    # interconexiones summary
    df_flow = DataFrame(
        name=String[],
        p_des=Float64[],
        p=Float64[],
        error=Float64[],
        rel_error=Float64[],
    )
    for (i, flow) in data["flows"]        
        p_des = flow["p_des"] * baseMVA
        p = 0
        for (index, fbus, tbus) in flow["branches"]            
            str_index = string(index)
            data["branch"][str_index]["br_status"] == 0 && continue
            p += data["branch"][str_index]["pf"] * baseMVA
        end                
        error = (p - p_des)
        rel_error = error / p_des
        push!(df_flow, (flow["name"], p_des, p, error, rel_error))
    end

    # generacion summary
    df_gen = DataFrame(
        ibus = Int[],
        id = String[],        
        pg_des = Float64[],
        pg = Float64[],
        error = Float64[],
        rel_error = Float64[],
    )

    for (i, gen) in data["gen"]
        !haskey(gen, "pg_des") && continue
        pg = gen["pg"] * baseMVA
        pg_des = gen["pg_des"] * baseMVA      
        _, ibus, id = gen["source_id"]
        error = (pg - pg_des)
        rel_error = error / pg_des        
        push!(df_gen, (ibus, id, pg_des, pg, error, rel_error))
    end
   
    XLSX.writetable(filename, 
        "FLOW" => df_flow,
        "GEN" => df_gen,
        overwrite = true
    )
end

