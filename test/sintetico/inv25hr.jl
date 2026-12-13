# Caso sintético con solución conocida.
#
# La verdad es test/sintetico/inv25hr.sav: la red de inv26pi con la demanda y la generación
# del un caso inv25hr de CAMMESA, armada con
# scratchpad/test-19-sintetico-sin-nemo/transferir_despacho.py y resuelta
# en PSSE. De ella se arma la PD (test/sintetico/pd_sintetica.jl) y se corre el estimador
# en dos variantes:
#
# - red_propia: desde el caso base normal de una hora de resto (inv26pi), como en una
#   corrida real. La red es la misma que la de la verdad salvo lo que tocó
#   ese script (estados de cargas, máquinas y las ramas reconectadas).
# - misma_red: sobre la red de la verdad, pero con la demanda de inv26pi como prior
#   (pseudo-mediciones). Sin error de modelo: lo que no recupera es por identificabilidad.
#
# Las tensiones no son observables (solo hay mediciones de P): los tests afirman sobre
# ángulos, flujos y demandas, y vm se informa.
#
# Variable global opcional: SALIDA_SINTETICO, carpeta de salida (por defecto test/output/sintetico).

const CASO_VERDAD = joinpath(dirname(dirname(@__DIR__)), "test", "sintetico", "inv25hr.sav")
const FECHA_SINTETICO = DateTime(2026, 2, 4, 14)   # hora de resto: get_base_case → inv26pi

dir_sintetico = joinpath(
    isdefined(Main, :SALIDA_SINTETICO) ? Main.SALIDA_SINTETICO : joinpath(dirname(@__DIR__), "output", "sintetico"),
    "inv25hr")
mkpath(dir_sintetico)

# verdad y PD sintética
data_verdad = cargar_verdad(CASO_VERDAD, FECHA_SINTETICO)
zip_sintetico, advertencias = armar_pd_sintetica(data_verdad, FECHA_SINTETICO, joinpath(dir_sintetico, "pd"))
prog = get_programacion_diaria(FECHA_SINTETICO; cache_dir=joinpath(dir_sintetico, "pd"))

# red_propia: caso base normal
data_base = get_base_case(FECHA_SINTETICO)
data_inicio = deepcopy(data_base)
sint_propia = estimar_sintetico(data_base, prog, data_verdad, dir_sintetico, "red_propia"; advertencias)

# misma_red: red de inv25hr con la demanda de inv26pi
data_misma = prepare_pm_case(CASO_VERDAD, FECHA_SINTETICO)
tomar_demanda!(data_misma, data_inicio)
sint_misma = estimar_sintetico(data_misma, prog, data_verdad, dir_sintetico, "misma_red"; advertencias)


@testset "sintético inv25hr" begin
    @testset "red_propia" begin
        @test sint_propia.results["termination_status"] in (LOCALLY_SOLVED, OPTIMAL)
    end
    @testset "misma_red" begin
        r = sint_misma.resumen
        @test sint_misma.results["termination_status"] in (LOCALLY_SOLVED, OPTIMAL)
        @test r.diferencias_topologia <= 10      # la red es la de la verdad
        @test r.max_region_sigma <= 1.0          # demanda por región dentro de σ
        @test r.rms_corredor_sigma <= 0.5        # intercambios dentro de σ/2 en RMS
        @test r.j_real <= 0.2 * r.m_real         # PD exacta: J real muy por debajo de m
    end
end
