# CasosProgramacionDiaria

Genera casos de PSSE (.sav) a partir de la programación diaria (PD) de CAMMESA.

El flujo es:
1. Descargar la PD.
2. Abrir el caso base de PSSE y pasarlo a PowerModels con PSSE2PowerModels.
3. Mapear al caso la generación, los intercambios y los límites de la PD.
4. Estimador de estado (JuMP + Ipopt).
5. Corrección de tensión: taps y shunts.
6. Exportar a PSSE.

Idioma del repo: español. Código, comentarios, commits y respuestas van en español.

## Requisitos y entorno
- **PSSE instalado localmente.** `psspy` se usa a través de PSSE2PowerModels.
  - Un proceso de Julia **no puede tener dos casos de PSSE abiertos**. Cada caso necesita su propio proceso.
  - En cambio, varios procesos en paralelo sí funcionan, y es la forma rápida de correr varias fechas.
- **Ipopt con el escalado por defecto.** Con PSSE de 64 bits ya no hace falta `nlp_scaling_method => "none"`, que evitaba el error de OpenBLAS en el entorno de 32 bits. Quitarlo bajó mucho las iteraciones del estimador.
- **Ipopt deja bloqueado su `output_file` hasta que corre el GC.** Hay que llamar a `GC.gc()` antes de leer o mover el log. Si no, dos corridas que comparten carpeta chocan (`INVALID_OPTION` o `Permission denied`).
- **API pública de CAMMESA** (`src/util/web_downloader.jl`). Corre en OpenShift y a veces se queda sin pods: responde 503 "Application is not available" a cualquier consulta, durante entre uno y varios minutos.
  - `_get_cammesa` reintenta con esperas de 5 a 90 s, unos 3 minutos en total.
  - Los ZIPs quedan en una caché compartida, `test/output/pd_cache/`, así que solo se consulta a CAMMESA una vez por fecha.
- **`Manifest.toml` no está versionado.** Un worktree nuevo necesita copiarlo para precompilar.

## Estructura
| Ruta | Contenido |
|---|---|
| `src/CasosProgramacionDiaria.jl` | Módulo y exports. |
| `src/util/web_downloader.jl` | Descarga y parseo de la PD (`get_programacion_diaria`). |
| `src/util/component_mapper.jl` | `get_base_case`, `prepare_pm_case` y los `map_*_to_case!`: generadores, intercambios (`flows`), límites y resumen por región. |
| `src/util/utils.jl` | `set_voltage_bounds!`, `set_load_bounds!`, `set_start_values!`, `export_case` (flujo de PSSE con controles). |
| `src/core/` | Extensiones de PowerModels: `ref`, `variable`, `constraint`, `constraint_template`, `objective`. |
| `src/form/` | Formulaciones `acp` y `apo`. |
| `src/prob/state_estimation.jl` | `run_state_estimation` / `build_state_estimation`. |
| `src/prob/voltage_correction.jl` | `run_voltage_correction`. |
| `src/cases/inv26pi.sav`, `inv26va.sav` | Casos base: `get_base_case` usa el de valle (`va`, 0 a 6 h) o el de pico (`pi`, resto) del año. En `otros/` hay escenarios que no se usan. |
| `test/calibracion/` | Selección de días representativos para calibrar los pesos. |
| `src/config/*.json` | Mapeo manual PD → caso (ver abajo). |
| `test/` | Tests por fecha. |

### Configuración (`src/config/`)
- `maqhid.json`, `valores_generadores.json`: nemotécnico de la PD → máquinas del caso (`[bus, id]`).
- `balance.json`: regiones de la PD → áreas de PSSE.
  - `RESTAR`: consumo incluido en la demanda neta de una región que se mide aparte, y que `map_summary_to_case!` descuenta.
  - PAT mide solo el área 21: `demanda neta − (PMAD-330→APPA-330) − ALUAEO − ALU1EO`. El total de la PD incluye a Aluar (área 16), que queda regulado por su corredor. No usar `[16, 21]`: el caso tiene la carga bruta de Aluar y varias máquinas propias que la PD no informa.
- `intercambios.json`: corredores de la PD (columnas de la PD) → ramas del caso.
  - `RESTAR_GENERACION` (opcional): nemos que la PD inyecta en el nodo de envío y que en el caso están detrás del corredor; se descuentan del flujo programado. Lo usa `PATAGONIA_ALUAR`: la PD pone la térmica de Aluar en PMAD-330.
- En todos los archivos, las claves de primer nivel que empiezan con `_` son notas o entradas desactivadas: `get_configuration_data` las descarta.
- `limites.json`: límites por componente identificados por `source_id`. Tiene precedencia sobre `set_load_bounds!`. Claves especiales:
  - `fp_libre`: carga con factor de potencia libre;
  - `grupo_balance`: traslado de generación entre barras mediante cargas ficticias.
- `flujo_monitoreado.json`: ramas con límite térmico en el estimador (`p² + q² ≤ rate_a²`, con `rate_a` = RATEA del caso), agrupadas: cada grupo lista los `source_id` completos (en los T3, con el número de devanado al final). Lo aplica `set_branch_limits!`. Hoy tiene un grupo, `TRAFOS_220KV_GBA`: el devanado 1 (220 kV) de los 35 T3 220/132 kV de GBA.
- `pesos.json`: σ de las mediciones y pseudo-mediciones del estimador WLS.
  - `intercambio.por_corredor` (opcional): σ propio de un corredor (`rel`, `min_mw`), calibrado con `test/calibracion/calibrar_pesos.jl`. Los demás corredores usan el general.
  - `demanda_region.por_region` (opcional): σ propio de la demanda neta de una región (p. ej. GBA, que no tiene mediciones en 132 kV y cuya demanda fija casi solo el total de la PD).
  - La variable de entorno `CPD_PESOS` hace que `get_configuration_data` lea los pesos de otro archivo. La usa la calibración, para no tocar el del repo.
- Los criterios por owner de PSSE están fijos en el código, porque no cambian con el caso: `CARGAS_FIJAS` y `CARGAS_NO_NEGATIVAS` en `utils.jl`, `OWNERS_HIDRO` en `component_mapper.jl`.

## Cómo se corre
- **El usuario corre los tests desde su REPL de Julia en VS Code:** `cd("test"); include("runtests.jl")`.
  - Claude no puede escribir en ese REPL.
  - Para que el usuario inspeccione algo, darle un script para `include` que deje las variables en el ámbito global.
- **Cada fecha es un archivo** `test/state_estimation/yyyy-mm-dd_HH.jl`. Deja en `test/output/<fecha>/`:
  - el `.sav`;
  - el `.xlsx` de resumen;
  - los logs de Ipopt (`*_se.log`, `*_vc.log`).

  Todo `test/output/` está ignorado por git.
- **Caso sintético** (`test/sintetico/`): la verdad es `test/sintetico/inv25hr.sav`, la red de `inv26pi` con la demanda y la generación de `inv25hr_original.sav`.
  - **Cómo se arma:** con `scratchpad/test-19-sintetico-sin-nemo/transferir_despacho.py` (PSSE34, `C:/python27/python.exe`). El comando está en su encabezado; hay que volver a correrlo si cambia `inv26pi`.
  - **PD sintética:** `armar_pd_sintetica` arma los CSV desde el caso y los comprime en `PDyymmdd.zip`, que se lee con `get_programacion_diaria(fecha; cache_dir)`.
  - **Dos variantes:**
    - `red_propia`: el estimador parte de `inv26pi`. Mezcla error de modelo con identificabilidad: los dos casos tienen cientos de ramas y barras distintas;
    - `misma_red`: el estimador corre sobre la red de `inv25hr` con la demanda de `inv26pi` como prior. No tiene error de modelo.
  - **Salida:** `test/output/sintetico/inv25hr/`, con un xlsx por variante.
  - **Barrido de ruido:** `test/sintetico/barrido_ruido.jl`, en `runtests` con ruido 0, 1 y 2σ y semillas 1 y 2 (5 estimaciones). Verifica que converja, que el estimador filtre el ruido de los corredores y que J crezca con ruido², con redundancia (m − n)/m ≈ 0,45. También se puede correr suelto con argumentos; el uso está en el encabezado del archivo.
  - **La verdad se abre con `cargar_verdad`**, que propaga la topología: `inv25hr` tiene 9,5 GW de máquinas en servicio en barras aisladas.
- **Días representativos para calibrar los pesos** (`test/calibracion/`):
  - `dias_representativos.jl` agrupa los días de la PD (k-means sobre demanda por región, generación por región y tipo, y corredores) y elige un día real por grupo, con horas de valle, resto y pico. Excluye junio de 2025 como representante: es el mes de validación de la tesis.
  - Las fechas elegidas quedan versionadas en `fechas_calibracion.csv`. El método y el uso están en el `README.md` de la carpeta.
  - Se corre con `julia --project=<repo> test/calibracion/dias_representativos.jl <dir_zips> <salida> [K]`. Los ZIP de 2025-01 a 2026-11 están en `Desktop/dia representativo/programacion/`.
  - `test_dias.jl` (en `runtests`) lo prueba con las PD de la caché.
  - `calibrar_pesos.jl` calibra los σ contra el valor esperado E_t del caso sintético, con esas horas. El método y el uso están en el mismo `README.md`.
    - Con `clases = corredores`, calibra un σ por corredor.
    - La regla por clase (generación por tecnología) no converge: la PD trae un sobrante de generación de 150–260 MW por hora, por máquinas sin mapear y pérdidas, que el estimador reparte en las mediciones con σ más grande. Según el usuario, no hay que corregirlo.
- **Las tensiones no son observables en el estimador.** Solo hay mediciones de P, y el objetivo no tiene términos de V ni de Q. vm queda libre dentro de las cotas y la define la corrección de tensión.
- **Para correr varias fechas, un proceso por fecha en paralelo:** `julia --project=<repo> <script> <args>`.
- **Las corridas propias de Claude no escriben en `test/output/`.** Así no pisan ni bloquean los archivos de una corrida que el usuario tenga en curso en su REPL.
- **`export_case` guarda `previo.sav` en el directorio de trabajo.** Los procesos lanzados en paralelo deben correr con su carpeta de salida como directorio de trabajo, para no dejar ni pisar ese archivo en la raíz del repo.
- **Nunca matar todos los `julia.exe`:** uno es el REPL del usuario. Detener solo los procesos lanzados por Claude.

### Guardar corridas para comparar (`scratchpad/`)
La carpeta `scratchpad/` en la raíz del repo está ignorada por git (`scratchpad/` en `.gitignore`). Guarda las corridas que se quieren comparar más adelante:

- **`scratchpad/scratchpad.md` es el índice:** una fila por prueba con fecha, rama, commit y una línea de resumen. Se actualiza al crear cada `testN/`.
- **Una subcarpeta por prueba:** `scratchpad/test1/`, `scratchpad/test2/`, …
  - Al terminar una corrida, mover ahí el contenido de `test/output/`.
  - Las corridas de Claude pueden escribir directamente en su subcarpeta.
- **Cada subcarpeta lleva un `README.md`** con:
  - **commit y rama** de la corrida (`git rev-parse --short HEAD`, `git branch --show-current`) y si había cambios sin commitear (`git status --short`);
  - **qué se hizo:** el cambio o la variante probada, los parámetros que se tocaron (p.ej. `max_iter`, pesos) y las fechas que se corrieron;
  - **resultados principales:** estado de Ipopt, iteraciones, J de las mediciones reales, demanda de GBA contra la PD, y las rutas de los .sav.
- **Para comparar**, leer los `README.md` y los archivos de salida de dos subcarpetas. No volver a correr una prueba que ya está guardada.

## Convenciones del modelo
- **Unidades:** pu con base 100 MVA. Los reportes en MW multiplican por `baseMVA`.
- **Hora de la PD:** las columnas van de `H01` a `H24`. `pd_hour_str(DateTime)` devuelve `H(h+1)`, así que las 03:00 son **H04**. Ojo al leer valores de la PD a mano.
- **Identificación de componentes:** por `source_id` de PSSE2PowerModels (`["LO", bus, "id"]`, `["BR", ...]`, ramas de T3 con su devanado). Los ids van con padding a 2 caracteres.
- **Qué trae PSSE2PowerModels:**
  - bus: `area`, `zone`, `owner`, `base_kv`;
  - load: `load_owner`, `scalable`;
  - gen: sin owner ni nombre;
  - branch: `rate_a` (RATEA / SBASE; 0 si el caso no tiene RATEA), `tm_min`/`tm_max` (RMIN/RMAX);
  - `angmin`/`angmax` = `shift` ± 30°: el límite angular se aplica al ángulo sobre la impedancia. Con ±30° fijo, un trafo con desfasaje de 30° (grupo de conexión) quedaba sin margen y no podía pasar potencia; así pasaba con TR 1521–1522, el de la solar VICTFV;
  - shunts conmutables: `bs_min`/`bs_max` (BSWMIN/BSWMAX) y `mode`.

  Si hace falta otro dato del caso, conviene agregarlo en el paquete y no fijarlo en el código. El paquete es del usuario: `C:\Users\User\Documents\GitHub\PSSE2PowerModels`. Cuando lo publica, se actualiza con `Pkg.update("PSSE2PowerModels")`.
- **`set_start_values!`:** fija el rango de los shunts con `mode == 0`.
- **`set_voltage_bounds!` corre después de `map_generators_to_case!`** (en `prepare_case!`) y solo da 0,90–1,10 a las barras con generadores en servicio. Si corre antes, las máquinas que la PD apaga dejan un piso de 0,90 que limita la carga de las cadenas radiales; así pasaba en Goya.
- **Penalidades del objetivo:** tienen que ser convexas y suaves, porque si no Ipopt regulariza el Hessiano en cada iteración y converge mal.
  - El movimiento de taps y shunts en la corrección de tensión usa pseudo-Huber (`_penalidad_movimiento`). Antes usaba `dt²/(dt²+ε²)`, que no es convexa.
  - Las bandas usan `softplus`.

## Datos de dominio (dados por el usuario)
- **Rangos especiales en `limites.json`:**
  - Brasil: LO 5010 y 5020, ±1300 MW cada una;
  - Paraguay: LO 43000, ±4000 MW;
  - Agua del Cajón: cargas ficticias LO 1200 → 1202, que trasladan generación entre barras de 132 kV.
- **GBA (área 4) no tiene mediciones en 132 kV.** Sus trafos 220/132 kV llevan un límite de ±280 MW.
- **Uruguay (área 99)** está fuera de las regiones de la PD.
- **Aluar** queda libre: la regula el intercambio PATAGONIA_ALUAR.
- **ME 621–624** (área 16) están apagadas en el caso base real.
- **Baterías (BESS):** el usuario las apaga en el .sav mientras no estén en servicio. No detectarlas por `pmin = -pmax`: hay máquinas de ±9999 que no son baterías.
- **Problemas de datos conocidos:**
  - importaciones IMACT* sin mapear;
  - varios cientos de MW por hora de térmicas, eólicas y solares sin mapear;
  - algunos `pmax` del .sav son menores que la PD (ELBIEO, LREYHB, SJMTEO).
- **La PD usa una red reducida en San Juan (CUY).**
  - S.JUAN 1 concentra casi toda la demanda de la provincia: en 2026-02-04 14h fueron ~600 MW netos.
  - P.RIEL 1 y ULLUM 1 concentran generación (−261 y −112 MW).
  - Los vínculos de la PD entre esos nodos no son flujos de las líneas físicas del caso, así que los corredores internos de San Juan dan residuos sistemáticos.
  - Para ver si un nodo de la PD es equivalente, calcular el balance de nodos de la PD (`scratchpad/analisis-chonda/balance_pd.jl`).
  - Los signos de la PD están bien: invertir un corredor rompe el balance del nodo vecino.
  - Es probable que otros corredores con residuo sistemático sean del mismo tipo: Villa Lía–T.Areco, Acindar.
- **Bypass en Ezeiza (GBA 500 kV).** Abasto, Ezeiza y Rodríguez tienen dos circuitos por tramo. En operación normal, un circuito Abasto–Ezeiza y uno Ezeiza–Rodríguez se unen por un bypass en Ezeiza y forman Abasto–Rodríguez directo.
  - En el caso es la barra 3003 (punto de bypass): `LII 3002 3003 "A "` + `LII 3003 3004 "B "`, con `LII 3000 3004 "B "` fuera de servicio.
  - La PD mide EZEIZA–RODRIG en el extremo Rodríguez, así que incluye la línea A y el tramo 3003–3004 B: EZ-ROD ≈ A + ABASTO–RODRIG. No es doble conteo.
- **Goya / Bella Vista (NEA).** Están al final de la cadena radial de 132 kV S.Catalina → Brugne → Bella Vista → Goya, con x total ≈ 0,29 pu. El caso no sostiene la tensión con la carga de la PD: si se fuerzan las cargas de Goya a ese nivel, el estimador da infactible aun con vmin 0,80. Pendiente revisar en el caso la compensación, los taps de los T3 de Goya (5216-5507-5650) o algún refuerzo.
- **Cañada Honda (CUY, barra 7532 a 33 kV)** es radial desde San Juan 132 kV y tiene generación solar chica (HON1FV, HON4FV). La LO 7532 tiene un tope de 30 MW en `limites.json`, pero de la misma barra cuelgan los alimentadores radiales 7541 y 7542.
- **Valle con el caso de pico:** en horas de valle el caso de pico trae reactivo capacitivo de sobra. Con factor de potencia fijo, el estimador infla la demanda de GBA para absorberlo; en 2026-03-27 03h fueron unos 1100 MW de más, entrando por Rodríguez 500/220. Se resolvió con el caso de valle `inv26va`: 4208 MW contra 4054 de la PD. Dejar libres los shunts en el estimador también lo corregía (ver abajo).

## Objetivo actual: rama `WLS`
`main` tiene el estimador original: objetivo cuadrático por medición y por área, más penalidad softplus en los trafos de GBA. El estado de `WLS` y sus pendientes están resumidos en `scratchpad/scratchpad.md`.

El objetivo es la rama **`WLS`** (creada desde `main`), que implementa el estimador de estado por mínimos cuadrados ponderados: `J = Σ((z−h)/σ)²`, con los pesos (σ) en configuración. Se arma desde `main`, trayendo de a poco lo que funcionó en las ramas de prueba.

### Ramas de prueba (solo referencia)
Las ramas siguientes **fueron pruebas**: no se mergean. Se leen (`git show <rama>:<archivo>`, `git diff main..<rama>`) para recuperar ideas y código ya validados, y se reimplementa en `WLS` solo lo que conviene.

| Rama | Qué se probó | Resultado |
|---|---|---|
| `feat/estimador-ponderado` | WLS con pesos en `src/config/pesos.json` y armado de mediciones en `src/util/measurements.jl`; pseudo-mediciones de carga (σ por región) y de generación para máquinas sin medición (`pg_base·k_gen`, σ 30 % de pmax). | Base del WLS. Sin pseudo-medición, los generadores sin medición actuaban como fuente libre. GBA necesita σ amplio (100 %) porque no tiene mediciones en 132 kV. |
| `feat/generadores-sin-medicion` | Modo "cero" (z = 0) para los generadores sin medición. | Descartado: no movió GBA y empeoró J. |
| `feat/escala-area` | Escala única de demanda por grupo de áreas (Uruguay, área 99), `pd = k·pd_base`, para regular su intercambio. | Sirve: converge en las 6 fechas, contra 3 con ITERATION_LIMIT sin escala. Las cargas negativas deben quedar fuera del grupo. |
| `refactor/simplificacion` | Límite de los trafos de GBA como `p_max` en `limites.json` (cota dura, `constraint_branch_p_max`), en lugar de penalidad en el objetivo; criterios por owner en una sección `owners` de `limites.json`; se eliminan el código muerto y el tratamiento de baterías. | Mismos resultados con un modelo más simple. 2026-03-27 03h queda en ITERATION_LIMIT por el problema de reactivo de abajo. |

**Prueba de shunts libres en el estimador** (scripts de scratch, sin rama). Los shunts son variables: los conmutables dentro de BSWMIN/BSWMAX y los capacitores fijos entre 0 y su valor.

| 2026-03-27 03h | PD | sin shunts libres | con shunts libres |
|---|---|---|---|
| Demanda GBA (MW) | 4054 | 5168 | 4184 |
| J de las mediciones reales | – | 1488 | 480 |

- 2026-06-03 01h pasa de ITERATION_LIMIT a óptimo.
- El caso de pico 2026-02-04 14h casi no cambia.
- Con solo los conmutables no alcanza.
- Falta definir cómo exportar al .sav los valores intermedios de los shunts fijos.

Referencia teórica: Abur & Expósito, *Power System State Estimation* (2004).
- Pseudo-mediciones: sección 1.3.
- WLS y WLS con restricciones: secciones 2.4–2.6 y 3.5.
- Detección de datos malos: capítulo 5.

## Forma de trabajo con el usuario
- **Rama de trabajo actual: `WLS`.** Para otros bloques, una rama por bloque (`feat/...`, `fix/...`, `refactor/...`), sin commitear directo en `main` salvo que el usuario lo pida.
- **No commitear automáticamente.** Los cambios de Claude quedan sin commitear para que el usuario los revise y los commitee junto con los suyos. Commitear solo si el usuario lo pide.
- **No tocar ni revertir los cambios sin commitear del usuario.**
- **Después de cambiar el estimador:**
  1. Validar las fechas de `test/state_estimation/` en paralelo.
  2. Guardar la corrida en `scratchpad/testN/` con su `README.md` y compararla con la anterior: estado de Ipopt, iteraciones, J de las mediciones reales, demanda de GBA contra la PD y flujos en los corredores.
  3. Pasar al usuario las rutas de los .sav.
- **Ante un resultado raro, diagnosticar antes de cambiar el modelo:**
  - balance global de la PD contra z y h;
  - residuos por intercambio;
  - reactivo por área: barras en vmax/vmin, generadores en qmin/qmax, MVAr de shunts.
- **Si Ipopt no converge, mirar el log y los duales antes de tocar pesos o tolerancias:**
  - `lg(rg)` positivo en casi todas las iteraciones indica falta de convexidad;
  - `inf_du` alto y estancado, con el paso recortado (`alpha_pr` chico), indica algún multiplicador que diverge.

  `scratchpad/analisis-vc/duales.jl` lista las restricciones y cotas con mayor |dual| y las ramas con el ángulo en su límite. Así se encontró el trafo con desfasaje de VICTFV.
