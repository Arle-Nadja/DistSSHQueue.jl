using Test
using DistSSHRun
using DistSSHQueue

const _SNAP_A = "20260101T000000Z-aaaaaa"
const _SNAP_B = "20260102T000000Z-bbbbbb"

function _snap_ok_doctor(session; deploy::Bool, ship_id = nothing)
    _ = session
    _ = ship_id
    deploy || return DistSSHRun.DoctorReport(false, DistSSHRun.SetupWarning[])
    return DistSSHRun.DoctorReport(true, DistSSHRun.SetupWarning[])
end

function _ok_ship(
        ship_id::AbstractString = _SNAP_A;
        hosts = DistSSHRun.HostResult[],
    )
    return DistSSHRun.SyncResult(
        true,
        Vector{DistSSHRun.HostResult}(hosts),
        false,
        DistSSHRun.SetupWarning[],
        "0"^40,
        String(ship_id),
    )
end

function _snap_job(proj::AbstractString; hosts = ["1*w1"], remote = "/deploy/a", id = nothing)
    write_shippable_project!(proj)
    script = joinpath(proj, "s.jl")
    write(script, "1\n")
    kw = Dict{String, Any}("project" => String(proj), "remote" => remote)
    j = if id === nothing
        DistSSHQueue.Job(; kind = :go, script = script, hosts = hosts, kwargs = kw)
    else
        DistSSHQueue.Job(; id = id, kind = :go, script = script, hosts = hosts, kwargs = kw)
    end
    return stamp_enqueue_verify!(j)
end

struct _SnapProbe
    modes::Vector{Symbol}
    ship_ids::Vector{Union{Nothing, String}}
    ship::DistSSHRun.SyncResult
end

function (p::_SnapProbe)(_, mode::Symbol; gitignore::Bool = true, ship_id = nothing)
    _ = gitignore
    push!(p.modes, mode)
    snap = ship_id === nothing ? nothing : String(ship_id)
    push!(p.ship_ids, snap)
    mode === :ship_tree && return p.ship
    return (; ok = true)
end

# Live argv on Linux (`/proc`) and macOS (`ps`). `Process.cmd` is always
# included so a finished child or a missing `/proc` still shows `--job-blob`.
function _proc_cmdline(proc::Base.Process)::String
    parts = String[string(proc.cmd)]
    pid = Int(getpid(proc))
    linux = "/proc/$(pid)/cmdline"
    if isfile(linux)
        push!(parts, replace(String(read(linux)), '\0' => ' '))
    else
        text = try
            strip(
                read(
                    addenv(`ps -ww -o args= -p $(pid)`, "LC_ALL" => "C"),
                    String,
                ),
            )
        catch
            ""
        end
        isempty(text) || push!(parts, text)
    end
    return join(parts, " ")
end

@testset "ship ship_id is pinned and not the job id" begin
    mktempdir() do d
        write(joinpath(d, "Project.toml"), "[deps]\n")
        j = _snap_job(d)
        probe = _SnapProbe(
            Symbol[], Union{Nothing, String}[], _ok_ship(_SNAP_A),
        )
        withenv(DistSSHQueue.NO_KIT_SETUP_ENV => nothing) do
            DistSSHQueue._queue_kit_setup!(
                j,
                Returns(nothing);
                kit_setup! = probe,
                kit_doctor! = _snap_ok_doctor,
            )
        end
        @test j.kwargs["ship_id"] == _SNAP_A
        @test j.kwargs["ship_id"] != j.id
        @test j.kwargs["ship_hosts"] == ["w1"]
        @test j.kwargs["ship_project"] == DistSSHQueue.canonical_local_path(d)
        @test j.kwargs["ship_deploy_root"] == "/deploy/a"
        @test probe.modes == [:remote_root, :ship_tree, :instantiate]
        @test probe.ship_ids[1] === nothing
        @test probe.ship_ids[2] === nothing
        @test probe.ship_ids[3] == _SNAP_A
        kw = DistSSHQueue.execute_kwargs(j)
        @test kw.ship_id == _SNAP_A
        @test !haskey(kw, :run_id)
        @test !haskey(kw, :ship_hosts)
        @test !haskey(kw, :ship_project)
        @test !haskey(kw, :ship_deploy_root)
        @test !haskey(kw, :job_id)
        @test kw.ship_id != j.id
    end
end

@testset "parent-only setup does not invent a ship_id" begin
    mktempdir() do d
        write_shippable_project!(d)
        j = DistSSHQueue.Job(;
            kind = :go,
            script = joinpath(d, "s.jl"),
            hosts = String[],
            kwargs = Dict{String, Any}("project" => String(d), "head_slots" => 1),
        )
        write(j.script, "1\n")
        stamp_enqueue_verify!(j)
        withenv(DistSSHQueue.NO_KIT_SETUP_ENV => nothing) do
            DistSSHQueue._queue_kit_setup!(j, Returns(nothing))
        end
        @test !haskey(j.kwargs, "ship_id")
        @test !haskey(DistSSHQueue.execute_kwargs(j), :ship_id)
    end
end

@testset "old jobs without ship_id stay unpinned" begin
    with_submit_project() do _, script
        q = Queue(; runner = _ -> nothing)
        id = submit!(q, script; head_slots = 1)
        loaded = job(q, id)
        @test !haskey(loaded.kwargs, "ship_id")
        @test !haskey(DistSSHQueue.execute_kwargs(loaded), :ship_id)
    end
end

@testset "jobs do not share ship_id kwargs" begin
    with_submit_project() do _, script
        q = Queue(; runner = _ -> nothing)
        a = submit!(q, script; head_slots = 1)
        b = submit!(q, script; head_slots = 1)
        ja = job(q, a)
        jb = job(q, b)
        @test ja.kwargs !== jb.kwargs
        DistSSHQueue._record_job_ship_id!(q.jobs[1], _SNAP_A, String[], ".", nothing)
        @test q.jobs[1].kwargs["ship_id"] == _SNAP_A
        @test !haskey(q.jobs[2].kwargs, "ship_id")
        @test q.jobs[1].kwargs !== q.jobs[2].kwargs
    end
end

@testset "explicit ship_id without context still reaches execute_kwargs" begin
    with_submit_project() do _, script
        q = Queue(; runner = _ -> nothing)
        id = submit!(q, script; head_slots = 1, ship_id = _SNAP_A)
        kw = DistSSHQueue.execute_kwargs(job(q, id))
        @test kw.ship_id == _SNAP_A
        @test !haskey(kw, :run_id)
        @test !haskey(kw, :ship_hosts)
    end
end

@testset "an existing ship_id is verified without shipping again" begin
    mktempdir() do d
        j = _snap_job(d)
        j.kwargs["ship_id"] = _SNAP_A
        probe = _SnapProbe(Symbol[], Union{Nothing, String}[], _ok_ship(_SNAP_B))
        checked = Ref(false)
        function check_pin(session; deploy, ship_id)
            checked[] = true
            @test ship_id == _SNAP_A
            return _snap_ok_doctor(session; deploy, ship_id)
        end
        withenv(DistSSHQueue.NO_KIT_SETUP_ENV => nothing) do
            DistSSHQueue._queue_kit_setup!(
                j, Returns(nothing); kit_setup! = probe, kit_doctor! = check_pin,
            )
        end
        @test probe.modes == [:instantiate]
        @test probe.ship_ids == [_SNAP_A]
        @test checked[]
        @test DistSSHQueue.execute_kwargs(j).ship_id == _SNAP_A
    end
end

@testset "reject obsolete and malformed pins before enqueue or launch" begin
    with_submit_project() do _, script
        q = Queue(; runner = _ -> nothing)
        @test_throws ArgumentError submit!(q, script; run_id = _SNAP_A)
        @test_throws ArgumentError submit!(q, script; ship_id = "invalid")
        @test_throws ArgumentError submit!(q, script; ship_id = 42)
        @test isempty(jobs(q))
        old = Job(; kind = :go, script, hosts = String[], kwargs = Dict{String, Any}("run_id" => _SNAP_A))
        @test_throws ArgumentError DistSSHQueue.execute_kwargs(old)
        @test_throws ArgumentError DistSSHQueue._queue_kit_setup!(old, Returns(nothing))
    end
end

@testset "A remains A after B ships" begin
    mktempdir() do d
        a = _snap_job(d; remote = "/deploy/a")
        b = _snap_job(d; remote = "/deploy/b")
        withenv(DistSSHQueue.NO_KIT_SETUP_ENV => nothing) do
            DistSSHQueue._queue_kit_setup!(
                a,
                Returns(nothing);
                kit_setup! = _SnapProbe(
                    Symbol[], Union{Nothing, String}[], _ok_ship(_SNAP_A),
                ),
                kit_doctor! = _snap_ok_doctor,
            )
            DistSSHQueue._queue_kit_setup!(
                b,
                Returns(nothing);
                kit_setup! = _SnapProbe(
                    Symbol[], Union{Nothing, String}[], _ok_ship(_SNAP_B),
                ),
                kit_doctor! = _snap_ok_doctor,
            )
        end
        @test a.kwargs["ship_id"] == _SNAP_A
        @test b.kwargs["ship_id"] == _SNAP_B
        @test DistSSHQueue.execute_kwargs(a).ship_id == _SNAP_A
        @test DistSSHQueue.execute_kwargs(b).ship_id == _SNAP_B
    end
end

@testset "ship_id survives jobs.toml reload" begin
    mktempdir() do d
        write_shippable_project!(d)
        script = joinpath(d, "s.jl")
        write(script, "1\n")
        store = joinpath(d, "jobs.toml")
        q = Queue(; store, runner = _ -> nothing)
        id = submit!(q, script, "1*w1"; project = String(d), remote = "/deploy/a")
        j = job(q, id)
        DistSSHQueue._record_job_ship_id!(j, _SNAP_A, ["1*w1"], d, "/deploy/a")
        DistSSHQueue.save_jobs(store, [j])
        loaded = only(DistSSHQueue.load_jobs(store))
        @test loaded.kwargs["ship_id"] == _SNAP_A
        @test loaded.id != _SNAP_A
        @test DistSSHQueue.execute_kwargs(loaded).ship_id == _SNAP_A
        q2 = Queue(; store, runner = _ -> nothing)
        load!(q2)
        @test job(q2, id).kwargs["ship_id"] == _SNAP_A
        @test DistSSHQueue.execute_kwargs(job(q2, id)).ship_id == _SNAP_A
    end
end

@testset "missing ship id does not fall back" begin
    mktempdir() do d
        write(joinpath(d, "Project.toml"), "[deps]\n")
        j = _snap_job(d)
        blank = DistSSHRun.SyncResult(
            true,
            DistSSHRun.HostResult[],
            false,
            DistSSHRun.SetupWarning[],
            "0"^40,
            nothing,
        )
        err = try
            withenv(DistSSHQueue.NO_KIT_SETUP_ENV => nothing) do
                DistSSHQueue._queue_kit_setup!(
                    j, Returns(nothing);
                    kit_setup! = _SnapProbe(
                        Symbol[], Union{Nothing, String}[], blank,
                    ),
                )
            end
            nothing
        catch e
            e
        end
        @test err isa ErrorException
        @test occursin("result_ship_id", err.msg)
        @test !haskey(j.kwargs, "ship_id")
    end
end

@testset "mixed and missing ship hosts are refused" begin
    mktempdir() do d
        write(joinpath(d, "Project.toml"), "[deps]\n")
        j = _snap_job(d; hosts = ["1*w1", "1*w2"])
        mixed = _ok_ship(
            _SNAP_A;
            hosts = [
                DistSSHRun.HostResult("w1", true, "ok"),
                DistSSHRun.HostResult("w2", false, "down"),
            ],
        )
        err_mixed = try
            withenv(DistSSHQueue.NO_KIT_SETUP_ENV => nothing) do
                DistSSHQueue._queue_kit_setup!(
                    j, Returns(nothing);
                    kit_setup! = _SnapProbe(
                        Symbol[], Union{Nothing, String}[], mixed,
                    ),
                )
            end
            nothing
        catch e
            e
        end
        @test err_mixed isa ErrorException
        @test occursin("failed on hosts", err_mixed.msg)
        @test occursin("w2", err_mixed.msg)
        @test !haskey(j.kwargs, "ship_id")
        missing = _ok_ship(
            _SNAP_A;
            hosts = [DistSSHRun.HostResult("w1", true, "ok")],
        )
        j2 = _snap_job(d; hosts = ["1*w1", "1*w2"])
        err_missing = try
            withenv(DistSSHQueue.NO_KIT_SETUP_ENV => nothing) do
                DistSSHQueue._queue_kit_setup!(
                    j2, Returns(nothing);
                    kit_setup! = _SnapProbe(
                        Symbol[], Union{Nothing, String}[], missing,
                    ),
                )
            end
            nothing
        catch e
            e
        end
        @test err_missing isa ErrorException
        @test occursin("does not match", err_missing.msg)
        @test !haskey(j2.kwargs, "ship_id")
    end
end

@testset "ship_id context does not move to another host or root" begin
    mktempdir() do d
        write(joinpath(d, "Project.toml"), "[deps]\n")
        j = _snap_job(d; hosts = ["1*w1"], remote = "/deploy/a")
        DistSSHQueue._record_job_ship_id!(j, _SNAP_A, ["1*w1"], d, "/deploy/a")
        other = _snap_job(d; hosts = ["1*w2"], remote = "/deploy/a")
        other.kwargs["ship_id"] = _SNAP_A
        other.kwargs["ship_hosts"] = ["1*w1"]
        other.kwargs["ship_project"] = DistSSHQueue.canonical_local_path(d)
        other.kwargs["ship_deploy_root"] = "/deploy/a"
        session = DistSSHQueue._kit_setup_session(other, d; workers = ["1*w2"])
        err = try
            DistSSHQueue._assert_ship_id_context!(
                other, d, session, ["1*w2"],
            )
            nothing
        catch e
            e
        end
        @test err isa ErrorException
        @test occursin("recorded for hosts", err.msg)
        root = _snap_job(d; hosts = ["1*w1"], remote = "/deploy/b")
        root.kwargs["ship_id"] = _SNAP_A
        root.kwargs["ship_hosts"] = ["1*w1"]
        root.kwargs["ship_project"] = DistSSHQueue.canonical_local_path(d)
        root.kwargs["ship_deploy_root"] = "/deploy/a"
        session_b = DistSSHQueue._kit_setup_session(root, d; workers = ["1*w1"])
        err_root = try
            DistSSHQueue._assert_ship_id_context!(
                root, d, session_b, ["1*w1"],
            )
            nothing
        catch e
            e
        end
        @test err_root isa ErrorException
        @test occursin("recorded for remote", err_root.msg)
        err_swap = try
            DistSSHQueue._record_job_ship_id!(j, _SNAP_B, ["1*w1"], d, "/deploy/a")
            nothing
        catch e
            e
        end
        @test err_swap isa ErrorException
        @test occursin("already has ship_id", err_swap.msg)
        @test j.kwargs["ship_id"] == _SNAP_A
    end
end

@testset "persisted ship_id reaches detached execute argv" begin
    @test DistSSHRun.execute_detached_accepts(:ship_id; kind = :go)
    @test DistSSHRun.execute_detached_accepts(:ship_id; kind = :drive)
    let d = durable_tmpdir(; prefix = "distsshqueue-snap-")
        copy_registry_distsshrun_project!(d)
        mark = joinpath(d, "RAN")
        write(joinpath(d, "mark.jl"), "write($(repr(mark)), \"yes\")\n")
        store = joinpath(d, "jobs.toml")
        j = DistSSHQueue.Job(;
            kind = :go,
            script = joinpath(d, "mark.jl"),
            hosts = String[],
            kwargs = Dict{String, Any}(
                "project" => d,
                "ship_id" => _SNAP_A,
                "output_dir" => joinpath(d, "out"),
            ),
        )
        DistSSHQueue.save_jobs(store, [j])
        loaded = only(DistSSHQueue.load_jobs(store))
        kw = DistSSHQueue.execute_kwargs(loaded)
        @test kw.ship_id == _SNAP_A
        launched = DistSSHRun.execute!(
            loaded.kind,
            loaded.script,
            loaded.hosts;
            detached = true,
            job_id = loaded.id,
            kw...,
        )
        launched isa DistSSHRun.DetachedProcess || error("detached execute! did not return DetachedProcess")
        kp = launched::DistSSHRun.DetachedProcess
        cmd = _proc_cmdline(kp.process)
        try
            @test occursin("--job-blob", cmd)
            @test !occursin("--ship-id", cmd)
            blob_m = match(r"--job-blob\s+(/[^\s\",]+?\.toml)", cmd)
            @test blob_m !== nothing
            caps = blob_m.captures
            @test caps isa AbstractVector && !isempty(caps)
            cap1 = caps[1]
            @test cap1 isa AbstractString
            blob_text = read(String(cap1), String)
            @test occursin(_SNAP_A, blob_text)
            @test !occursin("ship_id = \"$(loaded.id)\"", blob_text)
            r = wait(kp)
            @test r.ok
            @test isfile(mark)
        catch
            process_running(kp.process) && kill(kp.process)
            try
                wait(kp.process)
            catch
            end
            rethrow()
        end
    end
end
