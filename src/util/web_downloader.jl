"""
Funciones para descargar la programacion diaria
"""
const NEMO = "PROGRAMACION_DIARIA"
const BASEURL = "https://api.cammesa.com/pub-svc"

# Esperas (s) entre reintentos. El servicio de CAMMESA corre en OpenShift y a veces
# se queda sin pods por alrededor de un minuto: responde 503 "Application is not available"
# a cualquier consulta. Los reintentos cortos por defecto de HTTP.jl no cubren esa caída.
const ESPERAS_REINTENTO = (5, 15, 30, 60, 90)

# Carpeta por defecto de la caché de ZIPs, compartida por todos los procesos y corridas
const PD_CACHE = joinpath(dirname(dirname(@__DIR__)), "test", "output", "pd_cache")


"""
    _get_cammesa(url, query, descripcion; readtimeout=60)

GET a la API de CAMMESA. Reintenta ante errores de red, 429 y 5xx, esperando
`ESPERAS_REINTENTO` entre intentos. Cualquier otro estado es un error inmediato.
"""
function _get_cammesa(url, query, descripcion; readtimeout=60)
    n = length(ESPERAS_REINTENTO) + 1
    for intento in 1:n
        r = try
            HTTP.get(url; query=query, retries=0, status_exception=false,
                connect_timeout=30, readtimeout=readtimeout)
        catch e
            e
        end

        r isa HTTP.Response && r.status == 200 && return r

        motivo = if r isa HTTP.Response
            r.status == 503 ? "HTTP 503, servicio de CAMMESA no disponible" : "HTTP $(r.status)"
        else
            first(first(split(sprint(showerror, r), '\n')), 200)
        end
        reintentable = !(r isa HTTP.Response) || r.status == 429 || r.status >= 500
        if !reintentable || intento == n
            error("No se pudo $descripcion: $motivo ($intento intento(s))")
        end

        espera = ESPERAS_REINTENTO[intento]
        @warn "No se pudo $descripcion ($motivo). Reintento $intento/$(n - 1) en $espera s"
        sleep(espera)
    end
end


"""
    get_doc_id(fecha::DateTime)

Consulta el servicio de CAMMESA para obtener la metadata del archivo
"""
function get_doc_id(fecha::DateTime)
    params = Dict(
        "fechadesde" => Dates.format(fecha, dateformat"yyyy-mm-ddTHH:MM:SS"),
        "fechahasta" => Dates.format(fecha, dateformat"yyyy-mm-ddTHH:MM:SS"),
        "nemo" => NEMO
    )
    r = _get_cammesa("$BASEURL/public/findDocumentosByNemoRango", params,
        "consultar la PD de $(Date(fecha)) en CAMMESA")
    return JSON3.read(String(r.body))
end


"""
    download_zip_file(datos_archivo, dir=".")

Descarga el archivo ZIP dado por los metadatos en la carpeta `dir`. Falla si la respuesta
no es un ZIP.
"""
function download_zip_file(datos_archivo, dir::AbstractString=".")
    params = Dict(
        "attachmentId" => datos_archivo["adjuntos"][1]["id"],
        "docId" => datos_archivo["id"],
        "nemo" => NEMO
    )
    zipfilename = joinpath(dir, datos_archivo["adjuntos"][1]["nombre"])
    r = _get_cammesa("$BASEURL/public/findAttachmentByNemoId", params,
        "descargar el archivo $(basename(zipfilename))"; readtimeout=120)

    # a veces CAMMESA responde 200 con otro documento (un listado de texto, o un JSON de
    # "Archivo no encontrado"): no se guarda nada que no sea un ZIP
    if length(r.body) < 4 || r.body[1:4] != UInt8['P', 'K', 0x03, 0x04]
        inicio = String(r.body[1:min(end, 80)])
        error("CAMMESA devolvió un archivo que no es ZIP para $(basename(zipfilename)): $(repr(inicio))")
    end

    # escribe en un temporal y renombra: otro proceso puede estar descargando la misma fecha
    mkpath(dir)
    tmp, io = mktemp(dir)
    try
        write(io, r.body)
    finally
        close(io)
    end
    mv(tmp, zipfilename; force=true)
    return abspath(zipfilename)
end


function pd_zip_filename(fecha::DateTime)
    return "PD" * Dates.format(fecha, "yymmdd") * ".zip"
end


"""
    download_programacion(fecha::DateTime, force::Bool=false; cache_dir=PD_CACHE)

Descarga el ZIP correspondiente a la fecha indicada en `cache_dir`. Si ya está
en la caché lo reutiliza, salvo que `force` sea `true`.
"""
function download_programacion(fecha::DateTime, force::Bool=false; cache_dir::AbstractString=PD_CACHE)
    zipname = pd_zip_filename(fecha)
    zipfile = joinpath(cache_dir, zipname)

    if isfile(zipfile) && !force
        @info "Usando PD ya descargada: $zipfile"
        return abspath(zipfile)
    end

    @info "Descargando PD para $(Date(fecha))"
    response = get_doc_id(fecha)
    candidatos = filter(d -> !isempty(d["adjuntos"]) && d["adjuntos"][1][:id] == zipname, response)
    if isempty(candidatos)
        error("CAMMESA no tiene publicada la PD $zipname para $(Date(fecha))")
    end
    return download_zip_file(candidatos[1], cache_dir)
end


"""
    parse_programacion(zipfile::AbstractString; tablas=nothing)

Lee los CSV del ZIP y los guarda como DataFrames, con los nombres de tablas y columnas en
mayúsculas. Con `tablas` (p.ej. `["BALANCE"]`) lee solo esas.
"""
function parse_programacion(zipfile::AbstractString; tablas=nothing)
    dataframes = Dict{String,DataFrame}()

    z = ZipFile.Reader(zipfile)
    try
        for f in z.files
            if endswith(f.name, ".csv")
                nombre = uppercase(replace(f.name, ".csv" => ""))
                tablas === nothing || nombre in tablas || continue
                df = CSV.read(f, DataFrame)
                rename!(uppercase, df)
                dataframes[nombre] = df
            end
        end
    finally
        close(z)
    end
    return dataframes
end

"""
    get_programacion_diaria(fecha::DateTime; cache_dir=PD_CACHE)

Devuelve la programacion diaria de CAMMESA con la fecha dada. El ZIP queda en
`cache_dir` (por defecto `test/output/pd_cache/`) y se reutiliza en las corridas siguientes.
"""
function get_programacion_diaria(fecha::DateTime; cache_dir::AbstractString=PD_CACHE)
    filename = download_programacion(fecha; cache_dir=cache_dir)
    data = parse_programacion(filename)
    return data
end
