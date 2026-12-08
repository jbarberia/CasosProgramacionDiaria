using CasosProgramacionDiaria
using PowerModels
using Ipopt
using JuMP
using DataFrames
using CSV
using JSON3
using Dates
using Test
using Logging

const IPOPT_OPCIONES = (
    "tol" => 1e-4,
    "max_iter" => 200,
    "acceptable_tol" => 1e-4,
    "acceptable_iter" => 15,
    "print_level" => 5,
    "nlp_scaling_method" => "none", # al parecer falla el caso aca
)

optimizer = JuMP.optimizer_with_attributes(Ipopt.Optimizer, IPOPT_OPCIONES...)

"Optimizador que además escribe la salida de Ipopt en `output_file`"
function optimizer_con_log(output_file::AbstractString)
    return JuMP.optimizer_with_attributes(Ipopt.Optimizer, IPOPT_OPCIONES..., "output_file" => output_file)
end

# Carpetas de salida (ignoradas por git):
#   test/output/pd_cache/          PD descargadas, se reusan entre corridas
#   test/output/<fecha_corrida>/   logs, salida de Ipopt y .sav de cada caso
const OUTPUT_DIR = joinpath(@__DIR__, "output")
const CACHE_DIR = joinpath(OUTPUT_DIR, "pd_cache")
const RUN_DIR = joinpath(OUTPUT_DIR, Dates.format(now(), "yyyy-mm-dd_HHMMSS"))
mkpath(CACHE_DIR)
mkpath(RUN_DIR)
println("Resultados de esta corrida en: $RUN_DIR")

cd(CACHE_DIR) do
    open(joinpath(RUN_DIR, "general.log"), "w") do log_file
        with_logger(SimpleLogger(log_file, Logging.Info)) do
            include("web_downloader.jl")
            include("component_mapper.jl")
            include("state_estimation.jl")
            # include("escenarios.jl")
        end
    end
end
