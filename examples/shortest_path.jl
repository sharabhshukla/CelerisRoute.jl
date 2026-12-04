# Your first shortest path.
#
# A truck has to get from Lisbon to Berlin. Every edge is one leg of the trip
# with a cost in euros. The Lyon -> Zurich leg has a negative cost because the
# truck carries paid freight on it; negative costs are fine on a DAG.
#
# Run with:  julia --project=examples examples/shortest_path.jl

using CelerisRoute

legs = [
    ("Lisbon", "Madrid") => 180,
    ("Lisbon", "Porto") => 90,
    ("Porto", "Madrid") => 120,
    ("Porto", "Bordeaux") => 310,
    ("Madrid", "Bordeaux") => 200,
    ("Madrid", "Lyon") => 330,
    ("Bordeaux", "Lyon") => 150,
    ("Bordeaux", "Paris") => 170,
    ("Lyon", "Zurich") => -40,
    ("Paris", "Berlin") => 320,
    ("Zurich", "Berlin") => 260,
]

# Vertices are named states. Here a state is just a city.
cities = ["Lisbon", "Porto", "Madrid", "Bordeaux", "Lyon", "Paris", "Zurich", "Berlin"]
states = StateSpace(city = cities)

graph = Graph(states)
for ((origin, destination), cost) in legs
    add_edge!(graph, (origin,), (destination,); cost)
end

# compile freezes the graph into a compact network that can be solved many times.
network = compile(graph)
println(network)

solution = solve(network, ("Lisbon",), ("Berlin",))
println("status: ", solution.status)
println("cost:   ", solution.cost)
println("route:  ", join((city for (city,) in solution.path), " -> "))

# Any pair of states can be asked for. Nothing leads from Paris to Zurich.
println("Paris to Zurich: ", solve(network, ("Paris",), ("Zurich",)).status)

# The solvers need an acyclic graph. Add a leg back to Lisbon and compile notices.
add_edge!(graph, ("Berlin",), ("Lisbon",); cost = 500)
looped = compile(graph)
println("still acyclic? ", is_acyclic(looped))
println("cycle found:   ", join((decode(states, v)[1] for v in find_cycle(looped)), " -> "))
