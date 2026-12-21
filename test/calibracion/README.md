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
