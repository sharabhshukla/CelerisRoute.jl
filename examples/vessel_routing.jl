# Route a tanker through a time-space network.
#
# The tanker starts empty in Dubai on day 1 and has to be back there, empty, on
# day 30. In between it can wait, sail, load in Dubai and sell its cargo in
# Mumbai, Singapore or Rotterdam.
#
# A state is (day, port, cargo) and every edge is one thing the vessel can do.
# Selling earns money, so that edge has a negative cost, and the cheapest path
# through the network is the most profitable voyage plan.
#
# Run with:  julia --project=examples examples/vessel_routing.jl

using CelerisRoute
using Printf

const DAYS = 1:30
const PORTS = ["Dubai", "Mumbai", "Singapore", "Rotterdam"]
const SAILING_DAYS = Dict(
    ("Dubai", "Mumbai") => 3,
    ("Dubai", "Singapore") => 7,
    ("Dubai", "Rotterdam") => 12,
    ("Mumbai", "Singapore") => 5,
    ("Mumbai", "Rotterdam") => 13,
    ("Singapore", "Rotterdam") => 16,
)
const FUEL_COST_PER_DAY = 10   # at sea
const PORT_FEE_PER_DAY = 1     # waiting in port
const LOADING_COST = 50        # buying and loading one cargo in Dubai
const SELLING_PRICE = Dict("Mumbai" => 140, "Singapore" => 230, "Rotterdam" => 420)
const FUEL_TANK = 20           # days of sailing the vessel can do on one tank

sailing_days(a, b) = get(SAILING_DAYS, (a, b), get(SAILING_DAYS, (b, a), nothing))

# ---- model: one state per (day, port, cargo), one edge per possible action ----
states = StateSpace(day = DAYS, port = PORTS, cargo = ["empty", "full"])
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = FUEL_TANK))

for day in DAYS, port in PORTS
    for cargo in ["empty", "full"]
        here = (day, port, cargo)
        if day + 1 in DAYS   # wait in port for a day
            add_edge!(graph, here, (day + 1, port, cargo); cost = PORT_FEE_PER_DAY)
        end
        for other in PORTS   # sail to another port
            duration = sailing_days(port, other)
            if duration !== nothing && day + duration in DAYS
                add_edge!(graph, here, (day + duration, other, cargo);
                          cost = FUEL_COST_PER_DAY * duration, resources = (fuel = duration,))
            end
        end
    end
    if day + 1 in DAYS
        if port == "Dubai"   # load: takes a day, the vessel becomes full
            add_edge!(graph, (day, port, "empty"), (day + 1, port, "full"); cost = LOADING_COST)
        else                 # sell: takes a day, the vessel becomes empty
            add_edge!(graph, (day, port, "full"), (day + 1, port, "empty"); cost = -SELLING_PRICE[port])
        end
    end
end

network = compile(graph)
println(network)

"Print one line per action, skipping the days spent waiting."
function print_voyage(path)
    for ((day, port, cargo), (next_day, next_port, next_cargo)) in zip(path, path[2:end])
        if next_port != port
            @printf("  day %2d  sail %s -> %s (%s), arrive on day %d\n", day, port, next_port, cargo, next_day)
        elseif next_cargo != cargo
            @printf("  day %2d  %s in %s\n", day, next_cargo == "full" ? "load" : "sell", port)
        end
    end
end

start = (1, "Dubai", "empty")
finish = (30, "Dubai", "empty")

# ---- solve: with unlimited fuel, then with the real tank ----------------------
dream = solve(network, start, finish; algorithm = :dag, unconstrained = true)
@printf("\nBest voyage with unlimited fuel: profit %.0f, %.0f days at sea\n", -dream.cost, dream.resources.fuel)
print_voyage(dream.path)

plan = solve(network, start, finish)
@printf("\nBest voyage on one tank (%d days at sea): profit %.0f, %.0f days at sea\n",
        FUEL_TANK, -plan.cost, plan.resources.fuel)
print_voyage(plan.path)
