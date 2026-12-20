
@testset failfast=true "hora programacion" begin
    @test CasosProgramacionDiaria.pd_hour_str(DateTime(2025,12,8,0))  == "H01"
    @test CasosProgramacionDiaria.pd_hour_str(DateTime(2025,12,8,23)) == "H24"
end

@testset failfast=true "component_mapper" begin
    fecha = DateTime(2025, 6, 6, 20, 00)  # 2025-06-06 20:00
    prog = get_programacion_diaria(fecha)
    data = get_base_case(fecha)
    
    @testset failfast=true "base case" begin
        # check types
        @test data isa Dict
        
        set_ac_pf_start_values!(data)
        optimizer = get_optimizer()
        results = solve_ac_pf(data, optimizer)        

        # verify if is solved
        @test results["termination_status"] in (LOCALLY_SOLVED, OPTIMAL)
        @test results["primal_status"] == FEASIBLE_POINT
    end
    
    @testset failfast=true "desired generation" begin        
        map_generators_to_case!(data, prog)
        gen_source_id = Dict(gen["source_id"][2:end] => gen for (k, gen) in data["gen"])
        
        @test isapprox(gen_source_id[[2628, "23"]]["pg_des"], 0.0)
        @test gen_source_id[[2628, "23"]]["gen_status"] == 0
        
        @test isapprox(gen_source_id[[2620, "1 "]]["pg_des"], 7.01)
        @test gen_source_id[[2620, "1 "]]["gen_status"] == 1

        # check desired generation in bounds
        for (i, gen) in data["gen"]
            p_des = get(gen, "pg_des", nothing)
            isnothing(p_des) && continue
            @test p_des <= gen["pmax"]
        end
    end

    @testset failfast=true "desired interchange" begin
        map_flows_to_case!(data, prog)
        interchange = Dict(flow["name"] => flow for (i, flow) in data["flows"])
        @test isapprox(interchange["PATAGONIA_S.A.OESTE_S.A.ESTE"]["p_des"], 0.02; atol=1e-4)
    end

    @testset failfast=true "demanda por región" begin
        map_summary_to_case!(data, prog)
        total = Dict(t["nombre"] => t["pd"] * data["baseMVA"] for (_, t) in data["area_totals"])
        hora = CasosProgramacionDiaria.pd_hour_str(fecha)
        balance = filter(row -> row.VARIABLE == "Demanda Neta", prog["BALANCE"])
        for row in eachrow(balance)
            row.RGE == "PAT" && continue
            haskey(total, row.RGE) && @test isapprox(total[row.RGE], row[hora])
        end

        # PAT sin Aluar: demanda neta - corredor - parques eólicos de Aluar
        @test total["PAT"] < only(balance[balance.RGE .== "PAT", hora])
        inter, gen = prog["INTERCONEXIONES"], prog["VALORES_GENERADORES"]
        corredor = only(inter[(inter.NODO1 .== "PMAD-330") .& (inter.NODO2 .== "APPA-330"), hora])
        eolica = sum(gen[in.(gen.GRUPO, Ref(["ALUAEO", "ALU1EO"])), hora])
        @test isapprox(total["PAT"], only(balance[balance.RGE .== "PAT", hora]) - corredor - eolica)
    end

    @testset failfast=true "par de intercambio invertido" begin
        prog_inv = Dict(
            "VALORES_GENERADORES" => DataFrame(GRUPO=["EOL"], H01=[10.0]),
            "INTERCONEXIONES" => DataFrame(NODO1=["B"], NODO2=["A"], H01=[-100.0]),
        )
        resta = Dict("INTERCONEXIONES" => [["A", "B"]], "VALORES_GENERADORES" => ["EOL"])
        @test CasosProgramacionDiaria._demanda_a_restar(resta, prog_inv, "H01") == 110.0
        resta["VALORES_GENERADORES"] = ["NO_ESTA"]
        @test CasosProgramacionDiaria._demanda_a_restar(resta, prog_inv, "H01") === nothing
    end
end
