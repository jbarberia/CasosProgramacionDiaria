"Prepara el caso con los datos de la programación diaria"
function preparar_caso!(data, prog)
    set_voltage_bounds!(data)
    map_generators_to_case!(data, prog)
    map_flows_to_case!(data, prog)
    map_bounds_to_case!(data, prog)
    map_summary_to_case!(data, prog)
    set_load_bounds!(data)
end


"""
Cantidad de iteraciones informada por Ipopt en su archivo de salida.
Ipopt mantiene el archivo abierto (bloqueado en Windows) hasta que se libera
el optimizador, por eso se llama al final del caso tras `GC.gc()`.
"""
function ipopt_iteraciones(archivo)
    isfile(archivo) || return missing
    texto = try
        read(archivo, String)
    catch e
        @warn "No se pudo leer $archivo: $(sprint(showerror, e))"
        return missing
    end
    m = match(r"Number of Iterations\.*:\s*(\d+)", texto)
    return m === nothing ? missing : parse(Int, m[1])
end


"Resumen de una optimización para comparar entre corridas"
function resumen_optimizacion(results)
    return Dict{String,Any}(
        "estado" => string(results["termination_status"]),
        "estado_primal" => string(results["primal_status"]),
        "objetivo" => isfinite(results["objective"]) ? results["objective"] : missing,
        "tiempo_s" => results["solve_time"],
    )
end


"Verifica la solución final (tras la corrección de tensión)"
function verificar_solucion(data, results)
    @test results["termination_status"] in (LOCALLY_SOLVED, OPTIMAL)
    @test results["primal_status"] == FEASIBLE_POINT

    solution = results["solution"]

    for (i, sol_bus) in solution["bus"]
        vm = sol_bus["vm"]
        @test vm <= data["bus"][i]["vmax"]
        @test vm >= data["bus"][i]["vmin"]
    end

    for (i, sol_gen) in solution["gen"]
        pg = sol_gen["pg"]
        @test pg <= data["gen"][i]["pmax"]
        @test pg >= data["gen"][i]["pmin"]

        if haskey(data["gen"][i], "pg_des")
            pg_des = data["gen"][i]["pg_des"]
            rel_error = 100 * (pg / pg_des - 1)
            if rel_error > 100
                source_id = data["gen"][i]["source_id"][2:end]
                @info "Generación lejos de lo programado" source_id rel_error pg pg_des
            end
        end
    end
end


"""
    correr_caso(fecha; comentario="")

Corre estimación de estado, corrección de tensión y exportación del caso.
Guarda en `RUN_DIR/<yyyy-mm-dd_HH>/`:
- `caso.log`: avisos e informes del mapeo y la optimización
- `ipopt_estimacion.txt`, `ipopt_correccion.txt`: salida de Ipopt
- `resumen.json`: estado, objetivo, iteraciones y tiempo de cada etapa
- `<yyyy-mm-dd_HH>.sav`: caso exportado a PSSE
y agrega una fila a `RUN_DIR/resumen.csv`.
"""
function correr_caso(fecha::DateTime; comentario::String="")
    nombre = Dates.format(fecha, "yyyy-mm-dd_HH")
    dir = joinpath(RUN_DIR, nombre)
    mkpath(dir)

    ipopt_se = joinpath(dir, "ipopt_estimacion.txt")
    ipopt_vc = joinpath(dir, "ipopt_correccion.txt")

    # la PD se descarga en el directorio actual (cache)
    prog = get_programacion_diaria(fecha)

    resumen = Dict{String,Any}("caso" => nombre, "fecha" => string(fecha), "comentario" => comentario)

    open(joinpath(dir, "caso.log"), "w") do io
        with_logger(SimpleLogger(io, Logging.Info)) do
            # PSSE guarda archivos auxiliares (previo.sav, debug.sav) en el directorio actual
            cd(dir) do
                data = get_base_case(fecha)
                preparar_caso!(data, prog)

                # estimación de estado
                set_start_values!(data)
                results = run_state_estimation(data, ACPPowerModel, optimizer_con_log(ipopt_se))
                resumen["estimacion"] = resumen_optimizacion(results)
                if !(results["termination_status"] in (LOCALLY_SOLVED, OPTIMAL))
                    @warn "La estimación de estado no convergió: $(results["termination_status"])"
                end
                update_data!(data, results["solution"])

                # corrección de tensión
                set_start_values!(data)
                results = run_voltage_correction(data, ACPPowerModel, optimizer_con_log(ipopt_vc))
                resumen["correccion"] = resumen_optimizacion(results)
                update_data!(data, results["solution"])

                verificar_solucion(data, results)
                export_case(data, "$nombre.sav")
            end
        end
    end

    # libera los optimizadores para que Ipopt cierre sus archivos de salida
    GC.gc()
    resumen["estimacion"]["iteraciones"] = ipopt_iteraciones(ipopt_se)
    resumen["correccion"]["iteraciones"] = ipopt_iteraciones(ipopt_vc)

    resumen["avisos"] = count(l -> startswith(l, "┌ Warning"), eachline(joinpath(dir, "caso.log")))

    open(joinpath(dir, "resumen.json"), "w") do io
        JSON3.pretty(io, resumen)
    end

    fila = DataFrame(
        caso = nombre,
        se_estado = resumen["estimacion"]["estado"],
        se_iter = resumen["estimacion"]["iteraciones"],
        se_objetivo = resumen["estimacion"]["objetivo"],
        se_tiempo_s = resumen["estimacion"]["tiempo_s"],
        vc_estado = resumen["correccion"]["estado"],
        vc_iter = resumen["correccion"]["iteraciones"],
        vc_objetivo = resumen["correccion"]["objetivo"],
        vc_tiempo_s = resumen["correccion"]["tiempo_s"],
        avisos = resumen["avisos"],
    )
    archivo_csv = joinpath(RUN_DIR, "resumen.csv")
    CSV.write(archivo_csv, fila; append=isfile(archivo_csv))

    return resumen
end


const CASOS = [
    (DateTime(2025, 6, 6, 20), ""),
    (DateTime(2025, 11, 29, 15), ""),
    (DateTime(2025, 2, 10, 14), "record del SADI de demanda"),
    (DateTime(2026, 2, 4, 14), ""),
    (DateTime(2026, 6, 3, 1), ""),
    (DateTime(2026, 3, 27, 3), "ATU2NUCL fuera de servicio"),
]

for (fecha, comentario) in CASOS
    @testset failfast=true "Estimador de estado $(Dates.format(fecha, "yyyy-mm-dd HH:MM"))" begin
        correr_caso(fecha; comentario)
    end
end
