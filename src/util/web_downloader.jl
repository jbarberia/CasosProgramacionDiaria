"""
Funciones para descargar la programacion diaria
"""
const NEMO = "PROGRAMACION_DIARIA"
const BASEURL = "https://api.cammesa.com/pub-svc"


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
    r = try
        HTTP.get("$BASEURL/public/findDocumentosByNemoRango";
            query=params, retries=3, connect_timeout=30, readtimeout=60)
    catch e
        error("No se pudo consultar la PD de $(Date(fecha)) en CAMMESA: $(sprint(showerror, e))")
    end
    return JSON3.read(String(r.body))
end


"""
    download_zip_file(datos_archivo)

Descarga el archivo ZIP dado por los metadatos.
"""
function download_zip_file(datos_archivo)
    params = Dict(
        "attachmentId" => datos_archivo["adjuntos"][1]["id"],
        "docId" => datos_archivo["id"],
        "nemo" => NEMO
    )
    zipfilename = datos_archivo["adjuntos"][1]["nombre"]
    r = try
        HTTP.get("$BASEURL/public/findAttachmentByNemoId";
            query=params, retries=3, connect_timeout=30, readtimeout=120)
    catch e
        error("No se pudo descargar el archivo $zipfilename: $(sprint(showerror, e))")
    end

    Base.open(zipfilename, "w") do io
        write(io, r.body)
    end
    return abspath(zipfilename)
end


function pd_zip_filename(fecha::DateTime)
    return "PD" * Dates.format(fecha, "yymmdd") * ".zip"
end


"""
    download_programacion(fecha::DateTime)

Descarga el ZIP correspondiente a la fecha indicada.
"""
function download_programacion(fecha::DateTime, force::Bool=false)
    zipfile = pd_zip_filename(fecha)

    if isfile(zipfile) && !force
        @info "Usando PD ya descargada: $(basename(zipfile))"
        return abspath(zipfile)
    end

    @info "Descargando PD para $(Date(fecha))"
    response = get_doc_id(fecha)
    candidatos = filter(d -> !isempty(d["adjuntos"]) && d["adjuntos"][1][:id] == zipfile, response)
    if isempty(candidatos)
        error("CAMMESA no tiene publicada la PD $zipfile para $(Date(fecha))")
    end
    return download_zip_file(candidatos[1])
end


"""
    parse_programacion(zipfile::AbstractString)

Lee todos los CSV dentro del ZIP y los guarda como DataFrames.
"""
function parse_programacion(zipfile::AbstractString)
    dataframes = Dict{String,DataFrame}()

    z = ZipFile.Reader(zipfile)
    try
        for f in z.files
            if endswith(f.name, ".csv")
                df = CSV.read(f, DataFrame)
                rename!(uppercase, df)
                dataframes[uppercase(replace(f.name, ".csv" => ""))] = df
            end
        end
    finally
        close(z)
    end
    return dataframes
end

"""
    get_programacion(fecha::DateTime)

Devuelve la programacion diaria de CAMMESA con la fecha dada
"""
function get_programacion_diaria(fecha::DateTime)
    filename = download_programacion(fecha)
    data = parse_programacion(filename)    
    # rm(filename)
    return data
end
