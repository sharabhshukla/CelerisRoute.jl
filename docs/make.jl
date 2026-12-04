# Builds the documentation:  julia --project=docs docs/make.jl
using Documenter
using CelerisRoute

DocMeta.setdocmeta!(CelerisRoute, :DocTestSetup, :(using CelerisRoute); recursive = true)

makedocs(;
    sitename = "CelerisRoute.jl",
    repo = Remotes.GitHub("sharabhshukla", "CelerisRoute.jl"),
    modules = [CelerisRoute],
    format = Documenter.HTML(; prettyurls = get(ENV, "CI", nothing) == "true", edit_link = "main",
                             size_threshold_warn = 300 * 2^10, size_threshold = 600 * 2^10),
    pages = [
        "Home" => "index.md",
        "Getting started" => "getting_started.md",
        "Guide" => [
            "Modelling" => "guide/modelling.md",
            "Resources" => "guide/resources.md",
            "Pricing" => "guide/pricing.md",
            "Fleet" => "guide/fleet.md",
            "Solver-neutral layer" => "guide/neutral.md",
            "Coluna integration" => "guide/coluna.md",
        ],
        "Concepts" => [
            "Guarantees" => "concepts/guarantees.md",
            "Limitations" => "concepts/limitations.md",
            "Performance" => "concepts/performance.md",
        ],
        "API reference" => "api.md",
        "Notes" => ["Reading notes" => "notes/reading.md"],
    ],
    checkdocs = :exports,
    warnonly = [:missing_docs, :cross_references],
)

deploydocs(; repo = "github.com/sharabhshukla/CelerisRoute.jl", devbranch = "main", push_preview = false)
