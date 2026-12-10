# importa utilidades
include(joinpath(@__DIR__, "utils.jl"))

# obtiene fecha
filename = basename(@__FILE__) |> splitext |> first
dir = joinpath(dirname(@__DIR__), "output", filename)
mkpath(dir)
fecha = DateTime(filename, dateformat"yyyy-mm-dd_HH")

# programacion diaria
prog = get_programacion_diaria(fecha)

# caso base - acá se puede ajustar algo al caso base
data = get_base_case(fecha)
prepare_case!(data, prog)

# estimador de estado 
set_start_values!(data)
optimizer = get_optimizer(output_file=joinpath(dir, "$(filename)_se.log"))
results_se = run_state_estimation(data, ACPPowerModel, optimizer)
update_data!(data, results_se["solution"])

# correccion de voltaje
set_start_values!(data)
optimizer = get_optimizer(output_file=joinpath(dir, "$(filename)_vc.log"))
results_vc = run_voltage_correction(data, ACPPowerModel, optimizer)
update_data!(data, results_vc["solution"])

# libera archivos
GC.gc()

# pruebas
@testset failfast=true "$filename" begin    
    test_solution(data, results_vc)
end

# exportar caso a PSSE y resumen de intercambios y demas
export_case(data, joinpath(dir, "$filename.sav"))
export_summary(data, joinpath(dir, "$filename.xlsx"))
