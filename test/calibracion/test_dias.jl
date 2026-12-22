# Test de la selección de días representativos con las PD de la caché (test/output/pd_cache).
include(joinpath(@__DIR__, "dias_representativos.jl"))

@testset "días representativos" begin
    cache = CasosProgramacionDiaria.PD_CACHE
    pd = leer_pd(cache)
    @test length(pd.fechas) >= 5

    # la hora 0 es la columna H01 (convención de pd_hour_str)
    i = 1
    f = pd.fechas[i]
    prog = CasosProgramacionDiaria.parse_programacion(joinpath(cache, CasosProgramacionDiaria.pd_zip_filename(DateTime(f))))
    bal = prog["BALANCE"]
    fila = bal[(bal.RGE .== "GBA") .& (uppercase.(bal.VARIABLE) .== "DEMANDA NETA"), :]
    j = findfirst(==(("demanda", "GBA")), pd.nombres)
    @test pd.datos[i, j, 1] == fila.H01[1]
    @test pd.datos[i, j, 24] == fila.H24[1]
    @test size(pd.datos) == (length(pd.fechas), length(pd.nombres), 24)

    res = seleccionar_dias(cache; k=2, ks=2:3)
    @test nrow(res.fechas_calibracion) == 3 * 2
    @test all(elegible, res.fechas_calibracion.fecha)          # nunca junio de 2025
    valle = res.fechas_calibracion[res.fechas_calibracion.tipo .== "valle", :]
    @test all(in(HORAS_VALLE), valle.hora)
    @test sum(unique(res.fechas_calibracion[:, [:escenario, :peso]]).peso) == length(pd.fechas)
end
