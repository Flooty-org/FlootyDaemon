module FlootyDaemon

using FlootyCore
using HTTP
using JSON
using Sockets

export run_daemon, daemon_status, daemon_models, daemon_model_status, daemon_peers, daemon_ticket, daemon_join, stop_daemon

const DEFAULT_PORT = 8081
const DEFAULT_HUB_PORT = 4434
const DEFAULT_PIDFILE = joinpath(homedir(), ".flooty", "daemon.pid")
const DEFAULT_PORTFILE = joinpath(homedir(), ".flooty", "daemon.port")

function _read_pid(path::AbstractString)
    isfile(path) || return nothing
    try
        pid = parse(Int, strip(read(path, String)))
        return pid > 0 ? pid : nothing
    catch
        return nothing
    end
end

function _running(pid::Integer)
    if Sys.iswindows()
        out = try
            readchomp(`tasklist /FI "PID eq $(Int(pid))" /NH`)
        catch
            return false
        end
        return occursin(Regex("\b$(Int(pid))\b"), out)
    else
        return ccall(:kill, Cint, (Cint, Cint), Int(pid), 0) == 0
    end
end

function _signal(pid::Integer, signal::Integer)
    if Sys.iswindows()
        if signal == Base.SIGKILL
            run(pipeline(`taskkill /PID $(Int(pid)) /F`, stdout = devnull, stderr = devnull); wait = true)
        else
            run(pipeline(`taskkill /PID $(Int(pid))`, stdout = devnull, stderr = devnull); wait = true)
        end
        return 0
    else
        return ccall(:kill, Cint, (Cint, Cint), Int(pid), Int(signal))
    end
end

function _write(path::AbstractString, value::AbstractString)
    mkpath(dirname(path))
    write(path, value)
    return nothing
end

function _remove(path::AbstractString)
    try rm(path; force = true) catch; end
    return nothing
end

function _base(port::Integer; host::AbstractString = "127.0.0.1")
    return "http://$(String(host)):$(Int(port))"
end

function _get_json(url::AbstractString; timeout::Integer = 5)
    response = HTTP.get(url; readtimeout=timeout, retry=false)
    return JSON.parse(String(response.body))
end

function daemon_status(port::Integer = DEFAULT_PORT; host::AbstractString = "127.0.0.1")
    # The first status call after idle can trigger a model/peer snapshot
    # refresh that takes several seconds; do not report the daemon as down.
    return _get_json(_base(port; host=host) * "/control/status"; timeout = 30)
end

function daemon_models(port::Integer = DEFAULT_PORT; host::AbstractString = "127.0.0.1")
    return _get_json(_base(port; host=host) * "/api/tags")
end

function daemon_model_status(port::Integer = DEFAULT_PORT; host::AbstractString = "127.0.0.1")
    return _get_json(_base(port; host=host) * "/v1/models"; timeout = 15)
end

function daemon_peers(port::Integer = DEFAULT_PORT; host::AbstractString = "127.0.0.1")
    status = daemon_status(port; host=host)
    return get(status, "peers", Any[])
end

function daemon_ticket(port::Integer = DEFAULT_PORT; host::AbstractString = "127.0.0.1")
    return _get_json(_base(port; host=host) * "/control/ticket"; timeout = 15)
end

function daemon_join(ticket::AbstractString, port::Integer = DEFAULT_PORT; host::AbstractString = "127.0.0.1")
    response = HTTP.post(_base(port; host=host) * "/control/join",
                         ["Content-Type" => "application/json"],
                         JSON.json(Dict("ticket" => String(ticket)));
                         readtimeout = 30, retry = false)
    return JSON.parse(String(response.body))
end

function _read_port(path::AbstractString = DEFAULT_PORTFILE)
    isfile(path) || return nothing
    try
        value = parse(Int, strip(read(path, String)))
        return value > 0 ? value : nothing
    catch
        return nothing
    end
end

function _print_json(value)
    println(JSON.json(value; pretty = 2))
    return nothing
end

function _help()
    println("Flooty daemon")
    println()
    println("Usage:")
    println("  flootyd [start] [options]")
    println("  flootyd serve [options]          Alias for start")
    println("  flootyd status [--host HOST] [--port PORT]")
    println("  flootyd models [--host HOST] [--port PORT]")
    println("  flootyd tags [--host HOST] [--port PORT]")
    println("  flootyd peers [--host HOST] [--port PORT]")
    println("  flootyd ticket [--host HOST] [--port PORT]")
    println("  flootyd join TICKET [--host HOST] [--port PORT]")
    println("  flootyd pi [--host HOST] [--port PORT] [--model ID] [--] [pi args...]")
    println("  flootyd stop [--pidfile PATH] [--portfile PATH]")
    println()
    println("serve options:")
    println("  --host HOST              Bind address (default: 127.0.0.1)")
    println("  --port PORT              Daemon port (default: 8081)")
    println("  --hub-port PORT          FlootyHub port (default: 4434)")
    println("  --pidfile PATH           PID file (default: ~/.flooty/daemon.pid)")
    println("  --portfile PATH          Port file (default: ~/.flooty/daemon.port)")
    println("  --no-compute             Local-only; do not start FlootyCompute")
    println("  --no-serve-models        Do not expose local GGUF models")
    println("  --no-mdns                Disable mDNS discovery")
    println("  --no-relay               Disable relay transport")
    println("  --membership-secret S    Shared P2P membership secret")
    println()
    println("pi options:")
    println("  --model ID               Flooty model id (default: first /v1/models entry)")
    println("  --                       Pass the remaining arguments to Pi unchanged")
    return 0
end

function _client_port(args::Vector{String}; default_port::Integer = DEFAULT_PORT)
    port = default_port
    i = 1
    while i <= length(args)
        if args[i] == "--port" && i + 1 <= length(args)
            port = parse(Int, args[i+1]); i += 2
        else
            i += 1
        end
    end
    return port
end

function _serve_main(args::Vector{String})
    host = "127.0.0.1"; port = DEFAULT_PORT; hub_port = DEFAULT_HUB_PORT
    pidfile = DEFAULT_PIDFILE; portfile = DEFAULT_PORTFILE
    serve_models = true; compute = true; enable_mdns = true; enable_relay = true
    membership_secret = ""
    i = 1
    while i <= length(args)
        arg = args[i]
        if arg == "--host" && i + 1 <= length(args)
            host = args[i+1]; i += 2
        elseif arg == "--port" && i + 1 <= length(args)
            port = parse(Int, args[i+1]); i += 2
        elseif arg == "--hub-port" && i + 1 <= length(args)
            hub_port = parse(Int, args[i+1]); i += 2
        elseif arg == "--pidfile" && i + 1 <= length(args)
            pidfile = args[i+1]; i += 2
        elseif arg == "--portfile" && i + 1 <= length(args)
            portfile = args[i+1]; i += 2
        elseif arg == "--no-compute"
            compute = false; i += 1
        elseif arg == "--compute"
            compute = true; i += 1
        elseif arg == "--no-serve-models"
            serve_models = false; i += 1
        elseif arg == "--serve-models"
            serve_models = true; i += 1
        elseif arg == "--no-mdns"
            enable_mdns = false; i += 1
        elseif arg == "--no-relay"
            enable_relay = false; i += 1
        elseif arg == "--membership-secret" && i + 1 <= length(args)
            membership_secret = args[i+1]; i += 2
        elseif arg == "--help" || arg == "-h"
            return _help()
        else
            error("unknown serve option: $(arg)")
        end
    end
    if Threads.nthreads() == 1 && get(ENV, "FLOOTY_DAEMON_REEXEC", "") != "1"
        proj = Base.active_project()
        cmd = proj === nothing ?
            `$(Sys.BINDIR)/julia --threads=4 --startup-file=no -m FlootyDaemon serve $(args)` :
            `$(Sys.BINDIR)/julia --threads=4 --startup-file=no --project=$(proj) -m FlootyDaemon serve $(args)`
        try
            env = copy(ENV)
            env["FLOOTY_DAEMON_REEXEC"] = "1"
            run(setenv(cmd, env))
        catch err
            println(stderr, "flootyd: re-exec failed: ", sprint(showerror, err))
            return 1
        end
        return 0
    end
    run_daemon(host=host, port=port, hub_port=hub_port,
               pidfile=pidfile, portfile=portfile,
               serve_models=serve_models, enable_mdns=enable_mdns,
               enable_relay=enable_relay, compute=compute,
               membership_secret=membership_secret)
    return 0
end

function _client_main(command::AbstractString, args::Vector{String})
    host = "127.0.0.1"
    port = _read_port(DEFAULT_PORTFILE)
    port === nothing && (port = DEFAULT_PORT)
    i = 1
    while i <= length(args)
        if args[i] == "--host" && i + 1 <= length(args)
            host = args[i+1]; i += 2
        elseif args[i] == "--port" && i + 1 <= length(args)
            port = parse(Int, args[i+1]); i += 2
        elseif args[i] == "--help" || args[i] == "-h"
            return _help()
        else
            error("unknown $(command) option: $(args[i])")
        end
    end
    try
        if command == "status"
            _print_json(daemon_status(port; host=host))
        elseif command == "models"
            _print_json(daemon_model_status(port; host=host))
        elseif command == "tags"
            _print_json(daemon_models(port; host=host))
        elseif command == "peers"
            _print_json(daemon_peers(port; host=host))
        else
            error("unknown command: $(command)")
        end
    catch e
        message = sprint(showerror, e)
        if occursin("ECONNREFUSED", message) || occursin("connect:", message) ||
           occursin("Timeout", message) || e isa Base.IOError
            println(stderr, "flootyd: daemon not running at $(_base(port; host=host))")
            return 1
        end
        rethrow(e)
    end
    return 0
end

function _ticket_main(args::Vector{String})
    host = "127.0.0.1"
    port = _read_port(DEFAULT_PORTFILE)
    port === nothing && (port = DEFAULT_PORT)
    i = 1
    while i <= length(args)
        if args[i] == "--host" && i + 1 <= length(args)
            host = args[i+1]; i += 2
        elseif args[i] == "--port" && i + 1 <= length(args)
            port = parse(Int, args[i+1]); i += 2
        elseif args[i] == "--help" || args[i] == "-h"
            return _help()
        else
            error("unknown ticket option: $(args[i])")
        end
    end
    _print_json(daemon_ticket(port; host=host))
    return 0
end

function _join_main(args::Vector{String})
    host = "127.0.0.1"
    port = _read_port(DEFAULT_PORTFILE)
    port === nothing && (port = DEFAULT_PORT)
    ticket = ""
    i = 1
    while i <= length(args)
        if args[i] == "--host" && i + 1 <= length(args)
            host = args[i+1]; i += 2
        elseif args[i] == "--port" && i + 1 <= length(args)
            port = parse(Int, args[i+1]); i += 2
        elseif args[i] == "--help" || args[i] == "-h"
            return _help()
        elseif startswith(args[i], "--")
            error("unknown join option: $(args[i])")
        else
            ticket = args[i]; i += 1
        end
    end
    isempty(ticket) && error("join requires an endpoint ticket")
    _print_json(daemon_join(ticket, port; host=host))
    return 0
end

function _stop_main(args::Vector{String})
    pidfile = DEFAULT_PIDFILE; portfile = DEFAULT_PORTFILE
    i = 1
    while i <= length(args)
        if args[i] == "--pidfile" && i + 1 <= length(args)
            pidfile = args[i+1]; i += 2
        elseif args[i] == "--portfile" && i + 1 <= length(args)
            portfile = args[i+1]; i += 2
        elseif args[i] == "--help" || args[i] == "-h"
            return _help()
        else
            error("unknown stop option: $(args[i])")
        end
    end
    stopped = stop_daemon(pidfile, portfile)
    println(stopped ? "stopped" : "not running")
    return stopped ? 0 : 1
end

"""
Run the FlootyCore node as a daemon. Writes a pid file and the bound port,
then blocks until interrupted. Reuses an already-running daemon when the pid
file points at a live process.
"""
function _ensure_iroh_services_env!()
    !isempty(strip(get(ENV, "IROH_SERVICES_API_SECRET", ""))) && return nothing
    path = joinpath(homedir(), ".flooty", "iroh_services.key")
    if isfile(path)
        try
            ENV["IROH_SERVICES_API_SECRET"] = strip(read(path, String))
        catch
        end
    end
    return nothing
end

function run_daemon(; host::AbstractString = "127.0.0.1", port::Integer = DEFAULT_PORT,
                    hub_port::Integer = DEFAULT_HUB_PORT,
                    pidfile::AbstractString = DEFAULT_PIDFILE,
                    portfile::AbstractString = DEFAULT_PORTFILE,
                    serve_models::Bool = true,
                    enable_mdns::Bool = true,
                    enable_relay::Bool = true,
                    compute::Bool = true,
                    membership_secret::AbstractString = "")
    _ensure_iroh_services_env!()
    existing = _read_pid(pidfile)
    if existing !== nothing && _running(existing)
        error("Flooty daemon already running (pid $(existing))")
    end
    p2p_port = something(tryparse(Int, get(ENV, "FLOOTY_P2P_PORT", "")), 9091)
    p2p_api_port = something(tryparse(Int, get(ENV, "FLOOTY_P2P_API_PORT", "")), 9092)
    bootstrap = [String(strip(s)) for s in split(get(ENV, "FLOOTY_P2P_BOOTSTRAP", ""), ",")
                 if !isempty(strip(s))]
    topic = String(get(ENV, "FLOOTY_P2P_TOPIC", "flootycompute-nodes-v1"))
    secret = isempty(String(membership_secret)) ?
             String(get(ENV, "FLOOTY_MEMBERSHIP_SECRET", "")) : String(membership_secret)
    mdns = lowercase(strip(get(ENV, "FLOOTY_P2P_MDNS", "true"))) in ("1", "true", "yes") && enable_mdns
    relay = lowercase(strip(get(ENV, "FLOOTY_P2P_RELAY", "true"))) in ("1", "true", "yes") && enable_relay
    idle_unload = something(tryparse(Int, get(ENV, "FLOOTY_IDLE_UNLOAD_SECONDS", "0")), 0)
    config = FlootyCore.NodeConfig(host = String(host), port = Int(port),
                                   hub_host = "127.0.0.1", hub_port = Int(hub_port),
                                   hub_idle_unload = idle_unload,
                                   serve_models = serve_models,
                                   p2p_port = p2p_port, p2p_api_port = p2p_api_port,
                                   bootstrap_peers = bootstrap,
                                   discovery_topic = topic,
                                   enable_mdns = mdns,
                                   enable_relay = relay,
                                   compute = compute,
                                   membership_secret = secret)
    service, server = FlootyCore.start_node_server!(config)
    actual_port = Int(server.port)
    if actual_port == 0
        try
            actual_port = Int(Sockets.getsockname(server.http_server.listener.server::Base.IOServer)[2])
        catch
        end
    end
    _write(pidfile, string(getpid()))
    _write(portfile, string(actual_port))
    ticket_path = joinpath(homedir(), ".flooty", "remote_ticket")
    ticket = try
        FlootyCore.node_ticket(service)
    catch
        ""
    end
    if !isempty(ticket)
        _write(ticket_path, ticket)
    else
        Threads.@spawn begin
            for _ in 1:30
                sleep(1)
                t = try
                    FlootyCore.node_ticket(service)
                catch
                    ""
                end
                if !isempty(t)
                    _write(ticket_path, t)
                    break
                end
            end
        end
    end
    println("Flooty daemon pid=", getpid(), " port=", actual_port,
            " hub=", FlootyCore._hub_openai_base(service.config))
    flush(stdout)
    try
        while server.running
            sleep(1)
        end
    catch e
        e isa InterruptException || rethrow()
    finally
        try; FlootyCore.stop_node_server!(server); catch; end
        try; FlootyCore.stop_node!(service); catch; end
        _remove(pidfile)
        _remove(portfile)
    end
    return nothing
end

function stop_daemon(pidfile::AbstractString = DEFAULT_PIDFILE,
                     portfile::AbstractString = DEFAULT_PORTFILE)
    pid = _read_pid(pidfile)
    pid === nothing && return false
    try
        _signal(pid, Base.SIGTERM)
    catch
        return false
    end
    deadline = time() + 5
    while _running(pid) && time() < deadline; sleep(0.1); end
    _running(pid) && try _signal(pid, Base.SIGKILL) catch; end
    _remove(pidfile)
    _remove(portfile)
    return true
end

function _pi_main(args::Vector{String})
    host = "127.0.0.1"
    port = _read_port(DEFAULT_PORTFILE)
    port === nothing && (port = DEFAULT_PORT)
    model = ""
    pi_args = String[]
    i = 1
    while i <= length(args)
        arg = args[i]
        if arg == "--"
            append!(pi_args, args[i + 1:end])
            break
        elseif arg == "--host" && i + 1 <= length(args)
            host = args[i + 1]; i += 2
        elseif arg == "--port" && i + 1 <= length(args)
            port = parse(Int, args[i + 1]); i += 2
        elseif arg == "--model" && i + 1 <= length(args)
            model = args[i + 1]; i += 2
        elseif arg == "--help" || arg == "-h"
            println("Usage: flootyd pi [--host HOST] [--port PORT] [--model ID] [--] [pi args...]")
            println()
            println("Launch Pi with the FlootyDaemon provider selected.")
            println("The daemon must be running; a model is not required to start Pi.")
            return 0
        else
            push!(pi_args, arg); i += 1
        end
    end

    pi = Sys.which("pi")
    pi === nothing && error("pi is not installed or not on PATH")
    status = try
        daemon_model_status(port; host = host)
    catch err
        error("Flooty daemon not running at $(_base(port; host = host)): $(sprint(showerror, err))")
    end
    if isempty(model)
        for item in get(status, "data", Any[])
            id = get(item, "id", "")
            id isa AbstractString && !isempty(id) && (model = String(id); break)
        end
    end
    if isempty(model)
        tags = try
            daemon_models(port; host = host)
        catch
            Dict{String,Any}()
        end
        for item in get(tags, "models", Any[])
            id = get(item, "name", "")
            id isa AbstractString && !isempty(id) && (model = String(id); break)
        end
    end
    if isempty(model)
        model = "__flootyd_waiting__"
        println(stderr, "flootyd: no models are loaded; starting Pi in waiting state")
    end

    cmd = Cmd(vcat([String(pi), "--provider", "flootyd", "--model", model], pi_args))
    env = ["FLOOTYD_BASE_URL" => _base(port; host = host) * "/v1"]
    api_key = strip(get(ENV, "FLOOTYD_API_KEY", ""))
    isempty(api_key) || push!(env, "FLOOTYD_API_KEY" => api_key)
    process = run(setenv(cmd, env...))
    return Int(process.exitcode)
end

function (@main)(args::Vector{String})::Cint
    isempty(args) && return _serve_main(String[])
    command = args[1]
    rest = args[2:end]
    try
        if command in ("start", "serve")
            return _serve_main(rest)
        elseif command in ("status", "models", "tags", "peers")
            return _client_main(command, rest)
        elseif command == "ticket"
            return _ticket_main(rest)
        elseif command == "join"
            return _join_main(rest)
        elseif command == "pi"
            return _pi_main(rest)
        elseif command == "stop"
            return _stop_main(rest)
        elseif command in ("--help", "-h", "help")
            return _help()
        else
            error("unknown command: $(command)")
        end
    catch e
        println(stderr, "flootyd: ", sprint(showerror, e))
        return 1
    end
end

end # module FlootyDaemon
