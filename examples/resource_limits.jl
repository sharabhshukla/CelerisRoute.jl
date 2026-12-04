# Shortest path with resource limits.
#
# The same truck trip as in shortest_path.jl, but now every leg also takes
# driving hours and some legs use a toll motorway. The driver may drive at most
# 34 hours and the company pays for at most two toll legs.
#
# Resources add up along the path and must stay below their upper bound.
#
# Run with:  julia --project=examples examples/resource_limits.jl

using CelerisRoute

#  (from, to) => (cost, hours, toll legs)
legs = [
    ("Lisbon", "Madrid") => (180, 6, 1),
    ("Lisbon", "Porto") => (90, 3, 0),
    ("Porto", "Madrid") => (120, 6, 0),
    ("Porto", "Bordeaux") => (310, 11, 1),
    ("Madrid", "Bordeaux") => (200, 7, 1),
    ("Madrid", "Lyon") => (330, 12, 1),
    ("Bordeaux", "Lyon") => (150, 6, 0),
    ("Bordeaux", "Paris") => (170, 6, 1),
    ("Lyon", "Zurich") => (-40, 5, 0),
    ("Paris", "Berlin") => (320, 10, 1),
    ("Zurich", "Berlin") => (260, 9, 1),
]
cities = ["Lisbon", "Porto", "Madrid", "Bordeaux", "Lyon", "Paris", "Zurich", "Berlin"]

graph = Graph(StateSpace(city = cities))
add_resource!(graph, Resource(:hours; upper = 34))
add_resource!(graph, Resource(:tolls; upper = 2))
for ((origin, destination), (cost, hours, tolls)) in legs
    add_edge!(graph, (origin,), (destination,); cost, resources = (; hours, tolls))
end
network = compile(graph)

# Ignore the limits on purpose, to see what the cheapest route would need.
cheapest = solve(network, ("Lisbon",), ("Berlin",); algorithm = :dag, unconstrained = true)
println("cheapest route, limits ignored")
println("  route: ", join((city for (city,) in cheapest.path), " -> "))
println("  cost:  ", cheapest.cost, "  uses: ", cheapest.resources)

# The default algorithm respects every resource that has an upper bound.
best = solve(network, ("Lisbon",), ("Berlin",))
println("cheapest route within 34 hours and 2 toll legs")
println("  route: ", join((city for (city,) in best.path), " -> "))
println("  cost:  ", best.cost, "  uses: ", best.resources)
println("  labels created by the search: ", best.statistics.labels_created)

# With a limit nobody can meet, the status says so. No exception to catch.
strict = Graph(StateSpace(city = cities))
add_resource!(strict, Resource(:hours; upper = 28))
for ((origin, destination), (cost, hours, tolls)) in legs
    add_edge!(strict, (origin,), (destination,); cost, resources = (; hours))
end
println("with only 28 hours: ", solve(compile(strict), ("Lisbon",), ("Berlin",)).status)
