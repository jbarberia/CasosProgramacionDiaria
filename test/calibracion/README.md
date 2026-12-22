# Calibración de los pesos del estimador

## Días representativos (`dias_representativos.jl`)

Elige las fechas y horas para calibrar `src/config/pesos.json`: agrupa los días de la PD por
su estado operativo y toma un día real por grupo, con tres horas (valle, resto y pico).

```
julia --project=<repo> test/calibracion/dias_representativos.jl <dir_zips> <salida> [K]
```

- `<dir_zips>`: carpeta con los `PDyymmdd.zip`. No descarga nada.
- Sin `K`, se elige por el codo de la varianza explicada: el menor K a partir del cual sumar
  un grupo explica menos de 0,02 más.
- Tarda unos 100 s con 686 días, casi todo en leer los ZIP.

### Método
1. **Variables por hora, en tres bloques:**
   - demanda neta por región;
   - generación por región y tipo (`VALORES_GENERADORES`), hidro > 50 MW y bombeo;
   - corredores de `intercambios.json`, con `_flujo_programado`, el mismo armado que usa el
     estimador, más importación y exportación.

   Una variable entra si está en el 95 % de los días.
2. **Vector diario:** las 24 horas de cada variable, estandarizadas por variable. Cada
   bloque se divide por √(n.º de variables), para que los tres pesen lo mismo. Después,
   PCA hasta el 95 % de la varianza.
3. **Agrupamiento:** k-means con k-means++ y 20 arranques, con semilla fija.
4. **Representante de cada grupo:** el día más cercano al centroide, sin contar junio de 2025
   (`MESES_EXCLUIDOS`, mes de validación de la tesis). Esos días sí entran al agrupamiento.
5. **Horas:**
   - valle: mínimo de la demanda SADI entre las 0 y las 6 h;
   - pico: máximo del día;
   - resto: hora entre las 7 y las 18 h más cercana a la media del día.

### Salidas
| Archivo | Contenido |
|---|---|
| `metricas_k.csv` | Para K = 2 a 15: varianza explicada, silueta, y error RMSE (MW) de la demanda SADI y de los corredores al reemplazar cada día por su representante. |
| `clusters.csv` | Grupo, distancia al centroide, día de la semana y mes de cada día. |
| `perfiles.csv` | Demanda horaria por región, media del grupo y del representante. |
| `extremos.csv` | Los 10 días más alejados de su centroide. No se usan para calibrar. |
| `fechas_calibracion.csv` | Grupo, peso (cantidad de días), fecha, hora, tipo y demanda SADI. |

`fechas_calibracion.csv` se copia a esta carpeta para versionarlo. La versión actual sale de
686 PD (2025-01-01 a 2026-11-30) con K = 7, de las que entran 672.
- Faltan 13 días de julio a noviembre de 2026. Para esas fechas, CAMMESA entrega otro documento
  en lugar del ZIP: un listado de texto o un "Archivo no encontrado".
- 14 días se descartan por datos faltantes, casi todos de principios de enero de 2025.
- Algunos grupos separan años, no solo estaciones (primavera de 2025 y de 2026, invierno de
  2025 y de 2026), por los cambios de red y de parque de un año al otro.

### Diferencias con los scripts de `Desktop/dia representativo`
- **Hora:** H01 es la hora 0, como en `pd_hour_str`. Los scripts ponían H01 a la 01:00, así
  que cada "día" llevaba la H24 del día anterior.
- **Variables:** se agregan por región y tecnología. Los scripts usaban las ~760 unidades por
  separado, y el agrupamiento quedaba dominado por qué máquinas estaban en servicio.
- **K:** se elige por un criterio, y el representante excluye junio de 2025.

## Calibración de los σ (`calibrar_pesos.jl`)

Ajusta los σ de las mediciones de `pesos.json` con las horas de `fechas_calibracion.csv`.

```
julia --project=<repo> test/calibracion/calibrar_pesos.jl <dir_zips> <salida> [iteraciones] [semillas] [trabajadores] [estadistico]
```

- Por defecto: 3 iteraciones, 10 semillas, 6 procesos y `media` como estadístico.
- Cada iteración corre 32 estimaciones: las 21 horas reales y 11 del caso sintético. Tarda unos 8 minutos.
- **No toca `src/config/pesos.json`.** Los pesos de cada iteración se pasan a los procesos con la
  variable de entorno `CPD_PESOS`, que `get_configuration_data` lee en lugar del archivo del
  repo. El resultado queda en `<salida>/pesos_propuestos.json`.

### Regla
El residuo `r = z − h(x̂)` no es el error de la medición. Su varianza es Ω_ii = σ_i² − (H G⁻¹ Hᵀ)_ii,
menor que σ_i² (Abur & Expósito, sec. 5.3). Con los σ correctos, `media((r/σ)²)` no vale 1: vale la
redundancia local de cada clase de medición. Por eso cada clase t se compara con su valor
esperado E_t:

    σ_nuevo_t = σ_t · sqrt( media_real_t((r/σ)²) / E_t )

- **Clases:**
  - generación, por tecnología (las claves de `generador`, o `default`);
  - `intercambio`;
  - `demanda_region`.

  Las pseudo-mediciones no se calibran.
- **media_real_t:** residuos de las 21 horas, promediados con el peso de su grupo.
- **E_t:** caso sintético `misma_red`, sin error de modelo, con ruido = σ (nivel 1) y 10
  semillas. El nivel 0 se corre aparte, para informar J₀.
- **Exclusiones:** las mediciones de generación con una unidad en pmin/pmax, y las corridas que
  no convergen.
- **Iteración:** E_t depende de los σ, porque el ruido sintético se arma con ellos. Cada
  iteración corre todo con los pesos de la anterior, y el proceso corta cuando los factores
  quedan a menos de 5 % de 1.
- **Factor:**
  - multiplica `rel` (o `rel_pmax`) y `min_mw`;
  - se acota a [1/3, 3] por iteración;
  - vale 1 si la clase tiene menos de 10 residuos reales o sintéticos.
- **Estadístico `mediana`:** compara la mediana real con la sintética. Es robusto a los
  corredores con residuo sistemático, como los de San Juan.

### σ por corredor (`clases = corredores`)
Cada corredor es su propia clase y el resto de los σ queda fijo. El resultado va a
`intercambio.por_corredor` de `pesos.json` (`rel` y `min_mw` por nombre de corredor). Los
corredores que no están ahí usan los valores generales. Lo leen `build_measurements!` y la PD
sintética con `_pesos_corredor`.

- Un corredor que el caso no reproduce, con residuo sistemático, recibe un σ grande y deja de
  pesar en la estimación. Los que el caso reproduce bien conservan o achican su σ.
- **E por corredor:** la media sintética con ruido menos su J₀, acotada a [0,1; 1]. J₀ es el
  residuo que la PD sintética no reproduce aun sin ruido. Sin restarlo, E salía de hasta 3,9.
- **Cota acumulada:** el σ de cada corredor queda entre 0,5 y 2 veces el general
  (`ACUMULADO_CORREDOR`; el tope se puede cambiar con el argumento `tope_corredor`). Con tope 10
  (commit d28501c) los corredores sistemáticos quedaban casi ignorados, y fuera de muestra
  (junio de 2025) empeoraban los intercambios entre regiones. El tope se eligió entre 2, 3 y 10
  con las 7 fechas de test, no con junio: ver scratchpad test-27.
- **Corte:** el 90 % de los factores dentro de `tol`, porque con 21 horas y 20 semillas el
  factor de cada corredor tiene ruido de muestreo.
- Conviene correrlo con 20 semillas:
  `... calibrar_pesos.jl <dir_zips> <salida> 4 20 6 media corredores`.

**Por qué no la regla general:** con la regla por clase (test-23 del scratchpad), la generación
térmica y la FV no convergen. La PD trae entre 150 y 260 MW por hora más de generación de la
que el caso ubica, por máquinas sin mapear y diferencias de pérdidas. El estimador reparte ese
sobrante en las mediciones con σ más grande: cuanto más se agranda el σ de la generación, más
residuo absorbe.

### Salidas
| Archivo | Contenido |
|---|---|
| `iterN/pesos.json` | Pesos usados en la iteración N. |
| `iterN/calibracion.csv` | Por clase: n, media y mediana real y sintética, E_t, J₀ y factor. |
| `iterN/escenarios.csv` | Media real por clase y tipo de hora (valle, resto, pico), y su cociente con E_t. |
| `iterN/mayores.csv` | Mediciones reales con más aporte a J. |
| `iterN/estados.csv` | Estado de Ipopt e iteraciones de cada corrida. |
| `historia.csv` | Factor y σ por clase en cada iteración. |
| `pesos_propuestos.json` | Pesos después de la última iteración, con la nota `_calibracion`. |
