using CasosProgramacionDiaria
using PowerModels
using Ipopt
using JuMP
using DataFrames
using CSV
using JSON3
using Dates
using Test
include("utils.jl")

include("web_downloader.jl")
include("component_mapper.jl")

# casos de estado estimado
include("state_estimation/utils.jl")
include("state_estimation/2025-02-10_14.jl")
include("state_estimation/2025-06-06_20.jl")
include("state_estimation/2025-11-29_15.jl")
include("state_estimation/2026-02-04_14.jl")
include("state_estimation/2026-02-10_14.jl")
include("state_estimation/2026-03-27_03.jl")
include("state_estimation/2026-06-03_01.jl")

# caso sintético con solución conocida
include("sintetico/pd_sintetica.jl")
include("sintetico/utils.jl")
include("sintetico/inv25hr.jl")
include("sintetico/barrido_ruido.jl")

# selección de días representativos para calibrar los pesos
include("calibracion/test_dias.jl")

# include("escenarios.jl")

# elimina zips
rm.(filter(x -> endswith(x, ".zip"), readdir(".")))
rm.(filter(x -> endswith(x, ".sav"), readdir(".")))

