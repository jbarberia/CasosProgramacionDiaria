function get_optimizer(;
    tol=5e-4,
    max_iter=200,
    acceptable_tol=5e-4,
    acceptable_iter=15,
    print_level=5,
    # nlp_scaling_method="none",    
    kwds...
    )

    options = Dict(
        "tol" => tol,
        "max_iter" => max_iter,
        "acceptable_tol" => acceptable_tol,
        "acceptable_iter" => acceptable_iter,
        "print_level" => print_level,
        # "nlp_scaling_method" => nlp_scaling_method,
    )

    extra = Dict{String, Any}()
    for (k, v) in kwds
        extra[string(k)] = v
    end

    return JuMP.optimizer_with_attributes(
        Ipopt.Optimizer,
        merge(options, extra)...
    )
end
