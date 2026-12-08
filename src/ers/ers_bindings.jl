"""
    SimDES.ERS — Julia bindings for the InControl ERS (Enterprise Resource Simulator) engine.

Phase 1A of the ERS + Godot + SimFluid proof-of-concept. This module wraps the C ABI of
`libers-engine.so` (`ErsApiFunctions.h`, ERS 0.8.1) with `ccall`, plus a thin Julia layer for

- library loading, initialization, version and license information,
- `ModelContainer` / `Simulator` / `SubModel` construction and stepping,
- entities and the built-in transform component,
- POD data components defined as Julia `isbits` structs,
- local events and two-phase sync events whose bodies are Julia functions,
- sizing of the ERS job system (worker thread pool) so the HERMES hardware planner stays
  in charge of how many CPU cores ERS may use.

The engine is proprietary and license-gated. Nothing here is loaded unless `load!` or
`initialize!` is called, so `SimDES` keeps working on machines without ERS.

# Threading
ERS executes simulators on its own worker threads. Julia event handlers registered with
[`register_handler!`](@ref) are therefore invoked from foreign threads, which Julia adopts
automatically. Rules for handlers:
- register every handler before the first `update!`; the handler table is not locked,
- a handler may touch only state owned by the submodel it runs in (ERS guarantees one
  thread per submodel at a time) or use atomics,
- never call `update!` from inside a handler.
`update!` enters a GC-safe region while ERS runs, so Julia GC can proceed while the
calling thread waits on ERS workers.
"""
module ERS

const Libdl = Base.Libc.Libdl

export ers_available, ers_library_path, load!, is_loaded, initialize!, uninitialize!, is_initialized
export version, license_info, LicenseInfo
export SimulatorType, DISCRETE_EVENT, AGENT_BASED, CONTINUOUS, EMULATION
export ModelContainer, Simulator, create_container, add_simulator!, add_dependency!, start!, update!
export current_time, simulator_time, simulator_id, simulator_name, submodel_ptr, set_seed!, precision
export with_submodel, in_submodel, set_promise!, get_promise
export create_entity, destroy_entity!, entity_exists, find_entity
export set_position!, get_position, global_position
export register_component!, add_component!, get_component, set_component!, has_component
export register_handler!, schedule_local!, schedule_sync!, cancel_event!
export current_sync_sender, current_sync_target, last_callback_error, clear_callback_error!
export requested_worker_count, effective_worker_count, MIN_ERS_WORKERS
export simulation_speed_over_realtime
export registered_ers_type_names
export ERSLogEntry, ers_log_entries, clear_ers_logs!, ers_log_file_path, record_ers_log!, set_ers_log_level!
export to_ticks, from_ticks
export send_entity!, receive_entity!

# ─────────────────────────────────────────────────────────────────────────────
# Library loading
# ─────────────────────────────────────────────────────────────────────────────

const _DEFAULT_LIB_PATH = "/run/media/sourabh/SANDISK-2TB/antigravity/ERS_CPP/bin/GNU/libers-engine.so"

"""
    ers_library_path() -> String

Path of `libers-engine.so`: the `HERMES_ERS_LIB` environment variable if set, else the
default SDK location.
"""
ers_library_path() = get(ENV, "HERMES_ERS_LIB", _DEFAULT_LIB_PATH)

const _HANDLE = Ref{Ptr{Cvoid}}(C_NULL)
const _LIB_PATH = Ref{String}("")
const _INITIALIZED = Ref{Bool}(false)
const _FN_REFS = Ref{Ptr{Cvoid}}[]

"""
    ers_available(path = ers_library_path()) -> Bool

True if the ERS engine library exists at `path` (or is already loaded).
"""
ers_available(path::AbstractString = ers_library_path()) = is_loaded() || isfile(path)

is_loaded() = _HANDLE[] != C_NULL
is_initialized() = _INITIALIZED[]

"""
    load!(path = ers_library_path()) -> String

`dlopen` the ERS engine. Idempotent. Throws `ArgumentError` if the library is missing.
"""
function load!(path::AbstractString = ers_library_path())
    is_loaded() && return _LIB_PATH[]
    isfile(path) || throw(ArgumentError("ERS engine library not found at '$path' (set HERMES_ERS_LIB)"))
    _HANDLE[] = Libdl.dlopen(path, Libdl.RTLD_NOW | Libdl.RTLD_GLOBAL)
    _LIB_PATH[] = String(path)
    return _LIB_PATH[]
end

function _resolve(name::Symbol)::Ptr{Cvoid}
    is_loaded() || load!()
    p = Libdl.dlsym(_HANDLE[], name; throw_error = false)
    p === nothing && error("Symbol $name not found in $(_LIB_PATH[])")
    return p
end

"""
    @ersfn name RetType (ArgTypes...)

Define `name(args...)` as a `ccall` into the ERS library, resolving and caching the
symbol on first use.
"""
macro ersfn(name, ret, argtypes)
    ref = Symbol("_ref_", name)
    args = [Symbol("a", i) for i in 1:length(argtypes.args)]
    return esc(quote
        const $ref = Ref{Ptr{Cvoid}}(C_NULL)
        push!(_FN_REFS, $ref)
        function $name($(args...))
            p = $ref[]
            if p == C_NULL
                p = _resolve($(QuoteNode(name)))
                $ref[] = p
            end
            return ccall(p, $ret, $argtypes, $(args...))
        end
    end)
end

const EntityID = UInt64
const SimTime = UInt64

# ── Engine / license ─────────────────────────────────────────────────────────
@ersfn ERS_GetMajorVersion UInt32 ()
@ersfn ERS_GetMinorVersion UInt32 ()
@ersfn ERS_GetPatchVersion UInt32 ()
@ersfn ERS_Initialize Cvoid ()
@ersfn ERS_Uninitialize Cvoid ()
@ersfn ERS_IsDebugBuild Bool ()
@ersfn ERS_License_Check Bool ()
@ersfn ERS_License_DaysRemaining Cint ()
@ersfn ERS_License_LicenseType UInt8 ()
@ersfn ERS_License_MaxJobSystemCores UInt32 ()
@ersfn ERS_License_MaxComponentTypes UInt32 ()
@ersfn ERS_License_EditionName Ptr{UInt8} ()
@ersfn ERS_String_Destroy Cvoid (Ptr{Cvoid},)
@ersfn ERS_Logger_Info Cvoid (Cstring,)
@ersfn ERS_Logger_Warning Cvoid (Cstring,)
@ersfn ERS_Logger_Error Cvoid (Cstring,)
@ersfn ERS_Logger_SetLogLevel Cvoid (Cint,)
@ersfn ERS_Logger_AddCallback Csize_t (Ptr{Cvoid}, Ptr{Cvoid})
@ersfn ERS_Logger_RemoveCallback Cvoid (Csize_t,)

# ── ModelContainer / Simulator ───────────────────────────────────────────────
@ersfn ERS_ModelContainer_Create Ptr{Cvoid} ()
@ersfn ERS_ModelContainer_Release Cvoid (Ptr{Cvoid},)
@ersfn ERS_ModelContainer_GetSimulatorsCount Csize_t (Ptr{Cvoid},)
@ersfn ERS_ModelContainer_GetSimulator Ptr{Cvoid} (Ptr{Cvoid}, Cint)
@ersfn ERS_ModelContainer_GetSimulatorById Ptr{Cvoid} (Ptr{Cvoid}, Int32)
@ersfn ERS_ModelContainer_FindSimulatorByTag Ptr{Cvoid} (Ptr{Cvoid}, Cstring)
@ersfn ERS_ModelContainer_AddSimulator Ptr{Cvoid} (Ptr{Cvoid}, Cstring, UInt8)
@ersfn ERS_ModelContainer_AddSimulatorDependency Cvoid (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})
@ersfn ERS_ModelContainer_CurrentTime SimTime (Ptr{Cvoid},)
@ersfn ERS_ModelContainer_Update_Blocking Cvoid (Ptr{Cvoid}, SimTime)
@ersfn ERS_ModelContainer_SimulationSpeedOverRealtime Cdouble (Ptr{Cvoid},)
@ersfn ERS_ModelContainer_SetModelPrecision Cvoid (Ptr{Cvoid}, UInt64)
@ersfn ERS_ModelContainer_GetModelPrecision UInt64 (Ptr{Cvoid},)
@ersfn ERS_ModelContainer_IsStarted Bool (Ptr{Cvoid},)
@ersfn ERS_ModelContainer_SetSeed Cvoid (Ptr{Cvoid}, Csize_t)
@ersfn ERS_ModelContainer_Seed Csize_t (Ptr{Cvoid},)
@ersfn ERS_ModelContainer_Start Cvoid (Ptr{Cvoid},)

@ersfn ERS_Simulator_GetSubModel Ptr{Cvoid} (Ptr{Cvoid},)
@ersfn ERS_Simulator_GetName Ptr{UInt8} (Ptr{Cvoid},)
@ersfn ERS_Simulator_GetID Int32 (Ptr{Cvoid},)
@ersfn ERS_Simulator_GetSimulatorType UInt8 (Ptr{Cvoid},)
@ersfn ERS_Simulator_GetTimeStep UInt64 (Ptr{Cvoid},)
@ersfn ERS_Simulator_SetTimeStep Cvoid (Ptr{Cvoid}, UInt64)
@ersfn ERS_Simulator_GetCurrentTime SimTime (Ptr{Cvoid},)
@ersfn ERS_Simulator_IsRunTogether Bool (Ptr{Cvoid}, Int32)

# ── Thread-local submodel context ────────────────────────────────────────────
@ersfn ERS_ThreadLocal_GetSubModelOrNull Ptr{Cvoid} ()
@ersfn ERS_ThreadLocal_InsideSubModel Bool ()
@ersfn ERS_ThreadLocal_EnterSubModel Cvoid (Ptr{Cvoid},)
@ersfn ERS_ThreadLocal_ExitSubModel Cvoid ()
@ersfn ERS_ThreadLocal_GetCurrentSyncEvent Ptr{Cvoid} ()
@ersfn ERS_ThreadLocal_GetSyncEventTarget Int32 ()
@ersfn ERS_ThreadLocal_GetSyncEventSender Int32 ()

# ── SubModel / entities / components ─────────────────────────────────────────
@ersfn ERS_SubModel_Entity_Create_Name_Parent EntityID (Ptr{Cvoid}, Cstring, EntityID)
@ersfn ERS_SubModel_Entity_Destroy Bool (Ptr{Cvoid}, EntityID)
@ersfn ERS_SubModel_Entity_Exists Bool (Ptr{Cvoid}, EntityID)
@ersfn ERS_SubModel_FindEntity EntityID (Ptr{Cvoid}, Cstring)
@ersfn ERS_SubModel_GetComponent Ptr{Cvoid} (Ptr{Cvoid}, EntityID, UInt32)
@ersfn ERS_SubModel_AddDataComponent Ptr{Cvoid} (Ptr{Cvoid}, EntityID, UInt32)
@ersfn ERS_SubModel_HasComponent Bool (Ptr{Cvoid}, EntityID, UInt32)
@ersfn ERS_SubModel_GetSimulator Ptr{Cvoid} (Ptr{Cvoid},)
@ersfn ERS_SubModel_SendEntityTo EntityID (Ptr{Cvoid}, Int32, EntityID)
@ersfn ERS_SubModel_ReceiveEntityFrom EntityID (Ptr{Cvoid}, Int32, EntityID)
@ersfn ERS_SubModel_GetModelPrecision UInt64 (Ptr{Cvoid},)
@ersfn ERS_SubModel_GenerateRandomDouble Cdouble (Ptr{Cvoid}, Cdouble, Cdouble)
@ersfn ERS_SubModelRandomProperties_RandomNumberGenerator_Sample Cdouble (Ptr{Cvoid},)
@ersfn ERS_SubModelRandomProperties_DistributionFunctions_NegExp Cdouble (Ptr{Cvoid}, Cdouble)
@ersfn ERS_SubModelRandomProperties_DistributionFunctions_Uniform Cdouble (Ptr{Cvoid}, Cdouble, Cdouble)
@ersfn ERS_SubModelRandomProperties_DistributionFunctions_Triangular Cdouble (Ptr{Cvoid}, Cdouble, Cdouble, Cdouble)
@ersfn ERS_SubModelRandomProperties_DistributionFunctions_Erlang Cdouble (Ptr{Cvoid}, Cint, Cdouble)
@ersfn ERS_SubModelRandomProperties_DistributionFunctions_Normal Cdouble (Ptr{Cvoid}, Cdouble, Cdouble)

@ersfn ERS_GlobalComponentRegistry_RegisterComponent UInt32 (Cstring, Csize_t, Ptr{Cvoid}, Ptr{Cvoid})
@ersfn ERS_GlobalComponentRegistry_IsRegistered Bool (UInt32,)
@ersfn ERS_TransformComponent_TypeId UInt32 ()
@ersfn ERS_TransformComponent_SetPosition Cvoid (Ptr{Cvoid}, Cfloat, Cfloat, Cfloat)
@ersfn ERS_TransformComponent_Position_X Cfloat (Ptr{Cvoid},)
@ersfn ERS_TransformComponent_Position_Y Cfloat (Ptr{Cvoid},)
@ersfn ERS_TransformComponent_Position_Z Cfloat (Ptr{Cvoid},)
@ersfn ERS_TransformComponent_GlobalPosition_X Cfloat (Ptr{Cvoid},)
@ersfn ERS_TransformComponent_GlobalPosition_Y Cfloat (Ptr{Cvoid},)
@ersfn ERS_TransformComponent_GlobalPosition_Z Cfloat (Ptr{Cvoid},)

# ── ResourceComponent & TypeRegistry / TypeInfo reflection ───────────────────
@ersfn ERS_ResourceComponent_TypeId UInt32 ()
@ersfn ERS_ResourceComponent_RegisterType Cvoid (Ptr{Cvoid},)
@ersfn ERS_ResourceComponent_GetNumInputChannels Csize_t (Ptr{Cvoid},)
@ersfn ERS_ResourceComponent_GetNumOutputChannels Csize_t (Ptr{Cvoid},)
@ersfn ERS_ResourceComponent_GetInputChannel EntityID (Ptr{Cvoid}, Csize_t)
@ersfn ERS_ResourceComponent_GetOutputChannel EntityID (Ptr{Cvoid}, Csize_t)
@ersfn ERS_ResourceComponent_CloseAllInput Cvoid (Ptr{Cvoid},)
@ersfn ERS_ResourceComponent_OpenAllInput Cvoid (Ptr{Cvoid},)
@ersfn ERS_ResourceComponent_CloseAllOutput Cvoid (Ptr{Cvoid},)
@ersfn ERS_ResourceComponent_OpenAllOutput Cvoid (Ptr{Cvoid},)

@ersfn ERS_TypeRegistry_RegisterStruct Ptr{Cvoid} (Cstring,)
@ersfn ERS_TypeRegistry_GetTypeById Ptr{Cvoid} (UInt32,)
@ersfn ERS_TypeRegistry_GetTypeByName Ptr{Cvoid} (Cstring,)
@ersfn ERS_TypeInfo_AddField Cvoid (Ptr{Cvoid}, Cstring, UInt32, Csize_t, Bool)
@ersfn ERS_TypeInfo_Get_ID UInt32 (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Get_ComponentID UInt32 (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Get_Size Csize_t (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Get_Name Ptr{UInt8} (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Fields_Count Csize_t (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Get_Field Ptr{Cvoid} (Ptr{Cvoid}, Csize_t)
@ersfn ERS_TypeInfo_Field_Get_Offset Csize_t (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Field_Get_TypeInfo Ptr{Cvoid} (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Field_Get_Name Ptr{UInt8} (Ptr{Cvoid},)
@ersfn ERS_TypeInfo_Field_Get_ReadOnly Bool (Ptr{Cvoid},)

# ── Events ───────────────────────────────────────────────────────────────────
@ersfn ERS_EventScheduler_RegisterLocalEventType Ptr{Cvoid} (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring, Cstring, Csize_t, Cstring, Cint)
@ersfn ERS_EventScheduler_RegisterSyncEventType Ptr{Cvoid} (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, UInt32, Cstring, Cstring, Cstring, Cint)
@ersfn ERS_EventScheduler_ScheduleLocalEvent UInt64 (Cint, UInt64, Ptr{Cvoid}, Ptr{Cvoid})
@ersfn ERS_EventScheduler_CancelEvent Cvoid (UInt64,)
@ersfn ERS_EventScheduler_SetPromise Cvoid (UInt64, Int32)
@ersfn ERS_EventScheduler_GetPromise UInt64 (Int32,)
@ersfn ERS_EventScheduler_ScheduleSyncEvent Ptr{Cvoid} (UInt64, Int32, Ptr{Cvoid})
@ersfn ERS_EventScheduler_ExchangeSyncEventForEventID UInt32 (Ptr{Cvoid},)
@ersfn ERS_EventScheduler_AllocLocalEvent Ptr{Cvoid} (Ptr{Cvoid},)
@ersfn ERS_EventScheduler_FreeLocalEvent Cvoid (Ptr{Cvoid}, Ptr{Cvoid})
@ersfn ERS_SyncEvent_GetData Ptr{Cvoid} (Ptr{Cvoid},)

# ── Settings (erssettings.ini in the working directory) ──────────────────────
@ersfn ERS_Settings_GetSetting Ptr{UInt8} (Cstring, Cstring, Cstring)
@ersfn ERS_Settings_SetSetting Cvoid (Cstring, Cstring, Cstring)

# ─────────────────────────────────────────────────────────────────────────────
# Initialization, version, license
# ─────────────────────────────────────────────────────────────────────────────

function _take_string(p::Ptr{UInt8})::String
    p == C_NULL && return ""
    s = unsafe_string(p)
    ERS_String_Destroy(Ptr{Cvoid}(p))
    return s
end

"""
    version() -> VersionNumber

Version of the loaded ERS engine.
"""
version() = VersionNumber(Int(ERS_GetMajorVersion()), Int(ERS_GetMinorVersion()), Int(ERS_GetPatchVersion()))

"""
    LicenseInfo

Snapshot of the active ERS license.
"""
struct LicenseInfo
    valid           :: Bool
    edition         :: String
    license_type    :: Int
    days_remaining  :: Int
    max_job_cores   :: Int
    max_components  :: Int
end

"""
    license_info() -> LicenseInfo

Query the active license. Requires `initialize!`.
"""
function license_info()
    _require_init()
    return LicenseInfo(
        ERS_License_Check(),
        _take_string(ERS_License_EditionName()),
        Int(ERS_License_LicenseType()),
        Int(ERS_License_DaysRemaining()),
        Int(ERS_License_MaxJobSystemCores()),
        Int(ERS_License_MaxComponentTypes()),
    )
end

_require_init() = _INITIALIZED[] || error("ERS is not initialized; call SimDES.ERS.initialize!() first")

# Log levels as used by ERS_Logger_SetLogLevel (trace=0 … critical=5).
const _LOG_LEVELS = (trace = 0, debug = 1, info = 2, warning = 3, error = 4, critical = 5)
const _INT_TO_LEVEL = (:trace, :debug, :info, :warning, :error, :critical)

"""
    ERSLogEntry

Structured log entry captured from the native C++ ERS logger callback (`ERS_Logger_AddCallback`)
or structured HERMES–ERS bridge lifecycle hooks.
"""
struct ERSLogEntry
    seq       :: Int
    timestamp :: Float64
    sim_time  :: Float64
    level     :: Symbol
    source    :: Symbol
    message   :: String
    zone_id   :: Int
end

const _ERS_LOG_MAX          = 2000
const _ERS_LOG_LOCK         = ReentrantLock()
const _ERS_LOG_BUFFER       = ERSLogEntry[]
const _ERS_LOG_SEQ          = Ref{Int}(0)
const _ERS_LOG_CFUNC        = Ref{Any}(nothing)
const _ERS_LOG_CB_INSTALLED = Ref{Bool}(false)
const _ERS_LOG_CB_INDEX     = Ref{Csize_t}(0)
const _ERS_LOG_FILE_READY   = Ref{Bool}(false)

"""
    ers_log_file_path() -> String

Path to the crash-safe persistent ERS log file (configurable via `HERMES_ERS_LOG_FILE`,
default `"/tmp/hermes_ers.log"`).
"""
ers_log_file_path()::String = get(ENV, "HERMES_ERS_LOG_FILE", "/tmp/hermes_ers.log")

@inline function _format_log_timestamp(ts::Float64)::String
    sec = floor(Int64, ts)
    ms  = clamp(round(Int, (ts - sec) * 1000.0), 0, 999)
    return Libc.strftime("%Y-%m-%d %H:%M:%S", sec) * "." * lpad(string(ms), 3, '0')
end

@inline function _normalize_log_level(level::Symbol)::Symbol
    level === :warn && return :warning
    haskey(_LOG_LEVELS, level) && return level
    return :info
end

@inline _log_level_rank(level::Symbol)::Int = get(_LOG_LEVELS, _normalize_log_level(level), 2)

function _write_ers_log_file_line(entry::ERSLogEntry)
    path = ers_log_file_path()
    isempty(strip(path)) && return nothing
    try
        open(path, "a") do io
            zpart = entry.zone_id != 0 ? " [zone=$(entry.zone_id)]" : ""
            tpart = entry.sim_time > 0.0 ? " [t=$(round(entry.sim_time; digits=3))s]" : ""
            println(io, "[$(_format_log_timestamp(entry.timestamp))] [$(uppercase(String(entry.level)))] [$(entry.source)]$(tpart)$(zpart) $(entry.message)")
            flush(io)
        end
    catch
    end
    return nothing
end

"""
    record_ers_log!(level::Symbol, message::AbstractString; source = :ers_lifecycle, sim_time = 0.0, zone_id = 0) -> ERSLogEntry

Record an ERS lifecycle/diagnostic/C++ message into the in-memory bounded ring buffer
and immediately flush it to `ers_log_file_path()`.
"""
function record_ers_log!(
    level::Symbol,
    message::AbstractString;
    source::Symbol = :ers_lifecycle,
    sim_time::Real = 0.0,
    zone_id::Integer = 0,
)::ERSLogEntry
    norm_lvl = _normalize_log_level(level)
    ts = time()
    msg_str = String(chomp(String(message)))
    lock(_ERS_LOG_LOCK)
    try
        if !_ERS_LOG_FILE_READY[]
            path = ers_log_file_path()
            if !isempty(strip(path))
                try
                    open(path, "w") do io
                        println(io, "# HERMES InControl ERS Log Started at $(_format_log_timestamp(ts))")
                        flush(io)
                    end
                    _ERS_LOG_FILE_READY[] = true
                catch
                end
            end
        end
        _ERS_LOG_SEQ[] += 1
        entry = ERSLogEntry(_ERS_LOG_SEQ[], ts, Float64(sim_time), norm_lvl, source, msg_str, Int(zone_id))
        push!(_ERS_LOG_BUFFER, entry)
        if length(_ERS_LOG_BUFFER) > _ERS_LOG_MAX
            popfirst!(_ERS_LOG_BUFFER)
        end
        _write_ers_log_file_line(entry)
        return entry
    finally
        unlock(_ERS_LOG_LOCK)
    end
end

"""
    ers_log_entries(; since_seq = 0, min_level = :trace) -> Vector{ERSLogEntry}

Return captured ERS log entries with `seq > since_seq` and severity `>= min_level`.
"""
function ers_log_entries(; since_seq::Integer = 0, min_level::Symbol = :trace)::Vector{ERSLogEntry}
    min_rank = _log_level_rank(min_level)
    lock(_ERS_LOG_LOCK)
    try
        out = ERSLogEntry[]
        for e in _ERS_LOG_BUFFER
            if e.seq > since_seq && _log_level_rank(e.level) >= min_rank
                push!(out, e)
            end
        end
        return out
    finally
        unlock(_ERS_LOG_LOCK)
    end
end

"""
    clear_ers_logs!()

Clear the in-memory ERS log buffer (resets `seq` only on next process/init).
"""
function clear_ers_logs!()
    lock(_ERS_LOG_LOCK)
    try
        empty!(_ERS_LOG_BUFFER)
    finally
        unlock(_ERS_LOG_LOCK)
    end
    return nothing
end

function _ers_c_log_callback(level::Cint, msg_ptr::Ptr{UInt8}, _userdata::Ptr{Cvoid})::Cvoid
    try
        lvl_idx = Int(level)
        lvl = (0 <= lvl_idx <= 5) ? @inbounds(_INT_TO_LEVEL[lvl_idx + 1]) : :info
        msg = msg_ptr == C_NULL ? "" : unsafe_string(msg_ptr)
        isempty(msg) || record_ers_log!(lvl, msg; source = :ers_cpp)
    catch
    end
    return nothing
end

function _install_ers_log_callback!()
    _ERS_LOG_CB_INSTALLED[] && return nothing
    cb = @cfunction(_ers_c_log_callback, Cvoid, (Cint, Ptr{UInt8}, Ptr{Cvoid}))
    _ERS_LOG_CFUNC[] = cb
    _ERS_LOG_CB_INDEX[] = ERS_Logger_AddCallback(cb, C_NULL)
    _ERS_LOG_CB_INSTALLED[] = true
    return nothing
end

function _resolve_ers_log_level(log_level::Symbol)::Symbol
    if log_level !== :default
        return _normalize_log_level(log_level)
    end
    env_lvl = lowercase(strip(get(ENV, "HERMES_ERS_LOG_LEVEL", "")))
    if !isempty(env_lvl)
        s = _normalize_log_level(Symbol(env_lvl))
        haskey(_LOG_LEVELS, s) && return s
    end
    return :info
end

"""
    set_ers_log_level!(level::Symbol) -> Symbol

Dynamically update the active native ERS C++ logger threshold (`:trace`, `:debug`, `:info`,
`:warning`, `:error`, `:critical`).
"""
function set_ers_log_level!(level::Symbol)::Symbol
    norm = _normalize_log_level(level)
    if _INITIALIZED[]
        ERS_Logger_SetLogLevel(Cint(_LOG_LEVELS[norm]))
    end
    record_ers_log!(:info, "Set ERS native C++ log level to :$(norm)"; source = :ers_lifecycle)
    return norm
end

"""
    initialize!(; path = ers_library_path(), log_level = :default, require_license = true,
                max_workers = nothing) -> LicenseInfo

Load and initialize the ERS engine once per process, attach `ERS_Logger_AddCallback`, register the
Julia event types and return the license information. `max_workers` (the hardware planner's DES
thread budget) is written to the `performance.maxworkercount` setting before initialization; it is
raised to `MIN_ERS_WORKERS` if smaller and capped by the license inside ERS. It has no effect
once ERS is initialized. When `log_level === :default`, honors `ENV["HERMES_ERS_LOG_LEVEL"]`
or defaults to `:info`. With `require_license = true` (default) an unlicensed engine throws instead
of letting ERS start its interactive activation prompt later.
"""
function initialize!(; path::AbstractString = ers_library_path(), log_level::Symbol = :default,
                     require_license::Bool = true, max_workers::Union{Nothing, Integer} = nothing)
    first_init = !_INITIALIZED[]
    eff_level = _resolve_ers_log_level(log_level)
    if first_init
        load!(path)
        max_workers === nothing || _apply_worker_budget!(max_workers)
        ERS_Initialize()
        _INITIALIZED[] = true
        _install_ers_log_callback!()
        ERS_Logger_SetLogLevel(Cint(_LOG_LEVELS[eff_level]))
        _register_event_types!()
    elseif log_level !== :default
        ERS_Logger_SetLogLevel(Cint(_LOG_LEVELS[eff_level]))
    end
    info = license_info()
    if first_init
        record_ers_log!(
            info.valid ? :info : :error,
            "Initialized InControl ERS v$(version()) from '$(_LIB_PATH[])' | Edition: $(info.edition) | Valid: $(info.valid) | DaysRemaining: $(info.days_remaining) | MaxJobCores: $(info.max_job_cores) | EffectiveWorkers: $(effective_worker_count()) | MaxComponents: $(info.max_components) | LogLevel: :$(eff_level)";
            source = :ers_lifecycle,
        )
    end
    if require_license && !info.valid
        err_msg = "ERS has no valid license on this machine. Activate one first (ERS_License_Activate: " *
                  "0 = online key, 1 = free, 2 = air-gapped); see ERS_documentation/core/licenses."
        record_ers_log!(:critical, err_msg; source = :ers_lifecycle)
        error(err_msg)
    end
    return info
end

"""
    uninitialize!()

Shut the ERS engine down. ERS cannot be re-initialized in the same process afterwards.
"""
function uninitialize!()
    _INITIALIZED[] || return nothing
    if _ERS_LOG_CB_INSTALLED[]
        try
            ERS_Logger_RemoveCallback(_ERS_LOG_CB_INDEX[])
        catch
        end
        _ERS_LOG_CB_INSTALLED[] = false
    end
    ERS_Uninitialize()
    _INITIALIZED[] = false
    return nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# Time conversion
# ─────────────────────────────────────────────────────────────────────────────

"""
    to_ticks(seconds, precision) -> UInt64

Convert seconds to ERS integer ticks (`precision` ticks per second), rounding to nearest.
"""
to_ticks(seconds::Real, precision::Integer) = UInt64(round(max(0.0, Float64(seconds)) * precision))

"""
    from_ticks(ticks, precision) -> Float64
"""
from_ticks(ticks::Integer, precision::Integer) = Float64(ticks) / Float64(precision)

# ─────────────────────────────────────────────────────────────────────────────
# ModelContainer / Simulator
# ─────────────────────────────────────────────────────────────────────────────

@enum SimulatorType::UInt8 begin
    DISCRETE_EVENT = 0
    AGENT_BASED = 1
    CONTINUOUS = 2
    EMULATION = 3
end

"""
    Simulator

Handle to one ERS simulator (paired 1:1 with a submodel).
"""
struct Simulator
    ptr :: Ptr{Cvoid}
end

"""
    ModelContainer

Owning handle to an ERS model container. Release with `close` (also done by a finalizer).
"""
mutable struct ModelContainer
    ptr        :: Ptr{Cvoid}
    precision  :: UInt64
    simulators :: Vector{Simulator}
    function ModelContainer(ptr::Ptr{Cvoid}, precision::UInt64)
        mc = new(ptr, precision, Simulator[])
        finalizer(_finalize_container, mc)
        return mc
    end
end

function _finalize_container(mc::ModelContainer)
    if mc.ptr != C_NULL && _INITIALIZED[]
        ERS_ModelContainer_Release(mc.ptr)
    end
    mc.ptr = C_NULL
    return nothing
end

Base.close(mc::ModelContainer) = _finalize_container(mc)

"""
    create_container(; precision = 1_000_000, seed = 42) -> ModelContainer
"""
function create_container(; precision::Integer = 1_000_000, seed::Integer = 42)
    _require_init()
    p = ERS_ModelContainer_Create()
    p == C_NULL && error("ERS_ModelContainer_Create returned NULL")
    ERS_ModelContainer_SetModelPrecision(p, UInt64(precision))
    ERS_ModelContainer_SetSeed(p, Csize_t(seed))
    return ModelContainer(p, UInt64(precision))
end

precision(mc::ModelContainer) = mc.precision
set_seed!(mc::ModelContainer, seed::Integer) = ERS_ModelContainer_SetSeed(mc.ptr, Csize_t(seed))

"""
    add_simulator!(mc, name; type = DISCRETE_EVENT) -> Simulator
"""
function add_simulator!(mc::ModelContainer, name::AbstractString; type::SimulatorType = DISCRETE_EVENT)
    ERS_ModelContainer_FindSimulatorByTag(mc.ptr, name) == C_NULL ||
        throw(ArgumentError("simulator tag '$name' is already used in this container"))
    p = ERS_ModelContainer_AddSimulator(mc.ptr, name, UInt8(type))
    p == C_NULL && error("ERS_ModelContainer_AddSimulator returned NULL")
    sim = Simulator(p)
    push!(mc.simulators, sim)
    return sim
end

"""
    add_dependency!(mc, from, to)

Declare that `from` may send sync events to `to`.
"""
add_dependency!(mc::ModelContainer, from::Simulator, to::Simulator) =
    ERS_ModelContainer_AddSimulatorDependency(mc.ptr, from.ptr, to.ptr)

start!(mc::ModelContainer) = (ERS_ModelContainer_IsStarted(mc.ptr) || ERS_ModelContainer_Start(mc.ptr); mc)

current_time(mc::ModelContainer) = ERS_ModelContainer_CurrentTime(mc.ptr)
simulation_speed_over_realtime(mc::ModelContainer)::Float64 =
    mc.ptr == C_NULL ? 0.0 : Float64(ERS_ModelContainer_SimulationSpeedOverRealtime(mc.ptr))
simulator_time(sim::Simulator) = ERS_Simulator_GetCurrentTime(sim.ptr)
simulator_id(sim::Simulator) = ERS_Simulator_GetID(sim.ptr)
simulator_name(sim::Simulator) = _take_string(ERS_Simulator_GetName(sim.ptr))
submodel_ptr(sim::Simulator) = ERS_Simulator_GetSubModel(sim.ptr)

"""
    update!(mc, dt_ticks) -> UInt64

Advance the container by `dt_ticks` (blocking), returning the new container time. Runs
ERS in a GC-safe region so Julia callbacks on ERS worker threads can trigger GC.
"""
function update!(mc::ModelContainer, dt_ticks::Integer)
    mc.ptr == C_NULL && error("ModelContainer has been released")
    in_submodel() && error("update! must not be called while inside a submodel")
    start!(mc)
    p = _ref_ERS_ModelContainer_Update_Blocking[]
    if p == C_NULL
        p = _resolve(:ERS_ModelContainer_Update_Blocking)
        _ref_ERS_ModelContainer_Update_Blocking[] = p
    end
    gs = ccall(:jl_gc_safe_enter, Int8, ())
    try
        ccall(p, Cvoid, (Ptr{Cvoid}, UInt64), mc.ptr, UInt64(dt_ticks))
    finally
        ccall(:jl_gc_safe_leave, Cvoid, (Int8,), gs)
    end
    err = _CALLBACK_ERROR[]
    err === nothing || throw(ErrorException("Julia ERS event handler failed: " * err))
    return current_time(mc)
end

# ─────────────────────────────────────────────────────────────────────────────
# Submodel context
# ─────────────────────────────────────────────────────────────────────────────

in_submodel() = ERS_ThreadLocal_InsideSubModel()

"""
    with_submodel(f, sim)

Enter `sim`'s submodel on this thread, call `f(submodel_ptr)`, then exit.
Used for model construction outside of `update!`.
"""
function with_submodel(f, sim::Simulator)
    sm = submodel_ptr(sim)
    ERS_ThreadLocal_EnterSubModel(sm)
    try
        return f(sm)
    finally
        ERS_ThreadLocal_ExitSubModel()
    end
end

_current_submodel() = (p = ERS_ThreadLocal_GetSubModelOrNull(); p == C_NULL && error("not inside an ERS submodel"); p)

"""
    set_promise!(target_sim_id, delay_ticks)

From inside the sender submodel: promise never to send a sync event to `target_sim_id`
with a delay smaller than `delay_ticks` (`target_sim_id = -1` applies to all outgoing).
"""
set_promise!(target_id::Integer, delay_ticks::Integer) =
    ERS_EventScheduler_SetPromise(UInt64(delay_ticks), Int32(target_id))
get_promise(target_id::Integer) = ERS_EventScheduler_GetPromise(Int32(target_id))

# ─────────────────────────────────────────────────────────────────────────────
# Entities & components
# ─────────────────────────────────────────────────────────────────────────────

"""
    create_entity(sm, name = ""; parent = 0) -> EntityID
"""
function create_entity(sm::Ptr{Cvoid}, name::AbstractString = ""; parent::Integer = 0)
    nm = isempty(name) ? Cstring(C_NULL) : name
    return ERS_SubModel_Entity_Create_Name_Parent(sm, nm, EntityID(parent))
end
create_entity(name::AbstractString = ""; parent::Integer = 0) = create_entity(_current_submodel(), name; parent = parent)

destroy_entity!(sm::Ptr{Cvoid}, e::Integer) = ERS_SubModel_Entity_Destroy(sm, EntityID(e))
entity_exists(sm::Ptr{Cvoid}, e::Integer) = ERS_SubModel_Entity_Exists(sm, EntityID(e))
find_entity(sm::Ptr{Cvoid}, name::AbstractString) = ERS_SubModel_FindEntity(sm, name)

function _transform_ptr(sm::Ptr{Cvoid}, e::Integer; create::Bool = false)
    tid = ERS_TransformComponent_TypeId()
    p = ERS_SubModel_GetComponent(sm, EntityID(e), tid)
    if p == C_NULL && create
        p = ERS_SubModel_AddDataComponent(sm, EntityID(e), tid)
    end
    return p
end

"""
    set_position!(sm, entity, x, y, z)

Set (adding if needed) the entity's transform position.
"""
function set_position!(sm::Ptr{Cvoid}, e::Integer, x::Real, y::Real, z::Real)
    p = _transform_ptr(sm, e; create = true)
    p == C_NULL && error("cannot add TransformComponent to entity $e")
    ERS_TransformComponent_SetPosition(p, Cfloat(x), Cfloat(y), Cfloat(z))
    return nothing
end

function get_position(sm::Ptr{Cvoid}, e::Integer)
    p = _transform_ptr(sm, e)
    p == C_NULL && return nothing
    return (ERS_TransformComponent_Position_X(p), ERS_TransformComponent_Position_Y(p), ERS_TransformComponent_Position_Z(p))
end

function global_position(sm::Ptr{Cvoid}, e::Integer)
    p = _transform_ptr(sm, e)
    p == C_NULL && return nothing
    return (ERS_TransformComponent_GlobalPosition_X(p), ERS_TransformComponent_GlobalPosition_Y(p),
            ERS_TransformComponent_GlobalPosition_Z(p))
end

const _COMPONENT_IDS = Dict{DataType, UInt32}()

"""
    register_component!(T; name = string(nameof(T))) -> UInt32

Register an `isbits` Julia struct as a POD ERS data component. Must be called before the
containers using it are created. Counts against the license's component-type limit.
"""
function register_component!(::Type{T}; name::AbstractString = string(nameof(T))) where {T}
    isbitstype(T) || throw(ArgumentError("ERS data components must be isbits types, got $T"))
    _require_init()
    haskey(_COMPONENT_IDS, T) && return _COMPONENT_IDS[T]
    id = ERS_GlobalComponentRegistry_RegisterComponent(name, Csize_t(sizeof(T)), C_NULL, C_NULL)
    _COMPONENT_IDS[T] = id
    return id
end

_component_id(::Type{T}) where {T} = get(_COMPONENT_IDS, T) do
    throw(ArgumentError("component type $T is not registered; call register_component!($T)"))
end

"""
    add_component!(sm, entity, value::T) -> Ptr{T}
"""
function add_component!(sm::Ptr{Cvoid}, e::Integer, value::T) where {T}
    p = ERS_SubModel_AddDataComponent(sm, EntityID(e), _component_id(T))
    p == C_NULL && error("ERS_SubModel_AddDataComponent failed for $T on entity $e")
    unsafe_store!(Ptr{T}(p), value)
    return Ptr{T}(p)
end

"""
    get_component(sm, entity, T) -> Union{T, Nothing}

Copy of the component value (components may move in memory; never keep the pointer).
"""
function get_component(sm::Ptr{Cvoid}, e::Integer, ::Type{T}) where {T}
    p = ERS_SubModel_GetComponent(sm, EntityID(e), _component_id(T))
    return p == C_NULL ? nothing : unsafe_load(Ptr{T}(p))
end

function set_component!(sm::Ptr{Cvoid}, e::Integer, value::T) where {T}
    p = ERS_SubModel_GetComponent(sm, EntityID(e), _component_id(T))
    p == C_NULL && error("entity $e has no $T component")
    unsafe_store!(Ptr{T}(p), value)
    return value
end

has_component(sm::Ptr{Cvoid}, e::Integer, ::Type{T}) where {T} =
    ERS_SubModel_HasComponent(sm, EntityID(e), _component_id(T))

"""
    send_entity!(sm, target_sim_id, entity) -> EntityID

Sender side of an entity move (call inside a sync-event sender handler). Returns the
in-flight id to pass to `receive_entity!` on the target side.
"""
send_entity!(sm::Ptr{Cvoid}, target::Integer, e::Integer) = ERS_SubModel_SendEntityTo(sm, Int32(target), EntityID(e))

"""
    receive_entity!(sm, sender_sim_id, inflight_id) -> EntityID

Target side of an entity move; returns the entity id local to the target submodel.
"""
receive_entity!(sm::Ptr{Cvoid}, sender::Integer, inflight::Integer) =
    ERS_SubModel_ReceiveEntityFrom(sm, Int32(sender), EntityID(inflight))

# ─────────────────────────────────────────────────────────────────────────────
# Julia event handlers (local + sync events)
# ─────────────────────────────────────────────────────────────────────────────

# Local event payload stored in the ERS-allocated event block.
struct _LocalPayload
    handler :: UInt64
    arg     :: UInt64
    arg2    :: UInt64
end

# Sync event payload: sender and target handler ids plus two arguments. The sender
# handler's return value (if an Integer) replaces `arg` before the target side runs.
struct _SyncPayload
    sender_handler :: UInt64
    target_handler :: UInt64
    arg            :: UInt64
    arg2           :: UInt64
end

const _HANDLERS = Any[]
const _HANDLER_TAKES3 = Bool[]   # local-event handler accepts (sm, arg, arg2)
const _CALLBACK_ERROR = Ref{Union{Nothing, String}}(nothing)
const _ERROR_LOCK = Threads.SpinLock()
const _LOCAL_TYPE = Ref{Ptr{Cvoid}}(C_NULL)
const _SYNC_TYPE = Ref{Ptr{Cvoid}}(C_NULL)

const _LOCAL_TYPE_ID = 0x48524D535F4C4556   # "HRMS_LEV"
const _SYNC_TYPE_ID = 0x48524D535F534556    # "HRMS_SEV"

"""
    register_handler!(f) -> UInt64

Register an event handler and return its id. Local-event handlers are called as
`f(sm::Ptr{Cvoid}, arg::UInt64, arg2::UInt64)` when `f` has a 3-argument method, else as
`f(sm, arg)`. For a sync event the sender handler is called as `f(sm, arg, arg2)`; if it
returns an `Integer`, that value is passed as `arg` to the target handler
`g(sm, arg, arg2)`. Register all handlers before calling `update!`.
"""
function register_handler!(f)
    push!(_HANDLERS, f)
    push!(_HANDLER_TAKES3, hasmethod(f, Tuple{Ptr{Cvoid}, UInt64, UInt64}))
    return UInt64(length(_HANDLERS))
end

last_callback_error() = _CALLBACK_ERROR[]
clear_callback_error!() = (_CALLBACK_ERROR[] = nothing; nothing)

function _record_error(e, bt)
    msg = sprint(showerror, e, bt)
    lock(_ERROR_LOCK)
    try
        _CALLBACK_ERROR[] === nothing && (_CALLBACK_ERROR[] = msg)
    finally
        unlock(_ERROR_LOCK)
    end
    return nothing
end

@inline function _handler(id::UInt64)
    (id == 0 || id > length(_HANDLERS)) && error("invalid ERS handler id $id")
    return @inbounds _HANDLERS[id]
end

# void callback(void* data): run the Julia handler for a local event, then free the block.
function _local_event_cb(data::Ptr{Cvoid})::Cvoid
    try
        pl = unsafe_load(Ptr{_LocalPayload}(data))
        ERS_EventScheduler_FreeLocalEvent(data, _LOCAL_TYPE[])
        h = _handler(pl.handler)
        sm = ERS_ThreadLocal_GetSubModelOrNull()
        if @inbounds _HANDLER_TAKES3[pl.handler]
            h(sm, pl.arg, pl.arg2)
        else
            h(sm, pl.arg)
        end
    catch e
        _record_error(e, catch_backtrace())
    end
    return nothing
end

function _local_event_destroy_cb(data::Ptr{Cvoid})::Cvoid
    ERS_EventScheduler_FreeLocalEvent(data, _LOCAL_TYPE[])
    return nothing
end

_local_event_serialize_cb(::Ptr{Cvoid}, ::Ptr{Cvoid})::Cvoid = nothing
_local_event_alloc_cb()::Ptr{Cvoid} = ERS_EventScheduler_AllocLocalEvent(_LOCAL_TYPE[])

function _sync_sender_cb()::Cvoid
    try
        data = Ptr{_SyncPayload}(ERS_SyncEvent_GetData(ERS_ThreadLocal_GetCurrentSyncEvent()))
        pl = unsafe_load(data)
        if pl.sender_handler != 0
            r = _handler(pl.sender_handler)(ERS_ThreadLocal_GetSubModelOrNull(), pl.arg, pl.arg2)
            if r isa Integer
                unsafe_store!(data, _SyncPayload(pl.sender_handler, pl.target_handler, UInt64(r), pl.arg2))
            end
        end
    catch e
        _record_error(e, catch_backtrace())
    end
    return nothing
end

function _sync_target_cb()::Cvoid
    try
        pl = unsafe_load(Ptr{_SyncPayload}(ERS_SyncEvent_GetData(ERS_ThreadLocal_GetCurrentSyncEvent())))
        pl.target_handler != 0 &&
            _handler(pl.target_handler)(ERS_ThreadLocal_GetSubModelOrNull(), pl.arg, pl.arg2)
    catch e
        _record_error(e, catch_backtrace())
    end
    return nothing
end

_sync_serialize_cb(::Ptr{Cvoid}, ::Ptr{Cvoid})::Cvoid = nothing

function _register_event_types!()
    _LOCAL_TYPE[] == C_NULL || return nothing
    cb      = @cfunction(_local_event_cb, Cvoid, (Ptr{Cvoid},))
    destroy = @cfunction(_local_event_destroy_cb, Cvoid, (Ptr{Cvoid},))
    ser     = @cfunction(_local_event_serialize_cb, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}))
    alloc   = @cfunction(_local_event_alloc_cb, Ptr{Cvoid}, ())
    _LOCAL_TYPE[] = ERS_EventScheduler_RegisterLocalEventType(
        _LOCAL_TYPE_ID, cb, destroy, ser, alloc, "hermes_julia_local_event", "hermes_julia",
        Csize_t(sizeof(_LocalPayload)), @__FILE__, Cint(@__LINE__))
    _LOCAL_TYPE[] == C_NULL && error("ERS_EventScheduler_RegisterLocalEventType failed")

    snd  = @cfunction(_sync_sender_cb, Cvoid, ())
    tgt  = @cfunction(_sync_target_cb, Cvoid, ())
    sser = @cfunction(_sync_serialize_cb, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}))
    _SYNC_TYPE[] = ERS_EventScheduler_RegisterSyncEventType(
        _SYNC_TYPE_ID, snd, tgt, sser, UInt32(sizeof(_SyncPayload)), "hermes_julia_sync_event",
        "hermes_julia", @__FILE__, Cint(@__LINE__))
    _SYNC_TYPE[] == C_NULL && error("ERS_EventScheduler_RegisterSyncEventType failed")
    return nothing
end

"""
    schedule_local!(handler_id, arg = 0, arg2 = 0; delay = 0, priority = 0) -> UInt64

Schedule a local event in the current submodel, `delay` ticks from now. Returns the
event key (usable with `cancel_event!`).
"""
function schedule_local!(handler::UInt64, arg::Integer = 0, arg2::Integer = 0;
                         delay::Integer = 0, priority::Integer = 0)
    p = ERS_EventScheduler_AllocLocalEvent(_LOCAL_TYPE[])
    p == C_NULL && error("ERS_EventScheduler_AllocLocalEvent failed")
    unsafe_store!(Ptr{_LocalPayload}(p), _LocalPayload(handler, UInt64(arg), UInt64(arg2)))
    return ERS_EventScheduler_ScheduleLocalEvent(Cint(priority), UInt64(delay), p, _LOCAL_TYPE[])
end

"""
    schedule_sync!(target_sim_id, sender_handler, target_handler, arg = 0, arg2 = 0; delay = 0) -> UInt32

Schedule a two-phase sync event from the current submodel to simulator `target_sim_id`
(a dependency `current -> target` must exist). Pass `0` for a handler to skip that side.
"""
function schedule_sync!(target::Integer, sender_handler::UInt64, target_handler::UInt64,
                        arg::Integer = 0, arg2::Integer = 0; delay::Integer = 0)
    se = ERS_EventScheduler_ScheduleSyncEvent(UInt64(delay), Int32(target), _SYNC_TYPE[])
    se == C_NULL && error("ERS_EventScheduler_ScheduleSyncEvent failed (missing dependency or promise violation?)")
    d = ERS_SyncEvent_GetData(se)
    unsafe_store!(Ptr{_SyncPayload}(d), _SyncPayload(sender_handler, target_handler, UInt64(arg), UInt64(arg2)))
    return ERS_EventScheduler_ExchangeSyncEventForEventID(se)
end

cancel_event!(key::Integer) = ERS_EventScheduler_CancelEvent(UInt64(key))

current_sync_sender() = ERS_ThreadLocal_GetSyncEventSender()
current_sync_target() = ERS_ThreadLocal_GetSyncEventTarget()

# ─────────────────────────────────────────────────────────────────────────────
# Job system sizing (HERMES hardware planner integration)
# ─────────────────────────────────────────────────────────────────────────────
#
# ERS sizes its worker pool from the documented `[performance] maxworkercount` setting
# (erssettings.ini, read by ERS_Initialize) capped by the license. The pool is fixed for
# the life of the process, so the planner's DES thread budget is applied once, before
# initialization; finer control is done by partitioning (ERS runs at most one thread per
# simulator, so a 1-simulator model never uses more than one core for DES).
#
# Engine 0.8.1 aborts (std::out_of_range in the job system) when maxworkercount = 2, and
# rejects fewer than 2 workers, so the smallest safe pool is 3 workers.

const MIN_ERS_WORKERS = 3

"""
    requested_worker_count() -> Int

The `performance.maxworkercount` value ERS reads at initialization (0 if unset).
"""
function requested_worker_count()
    is_loaded() || load!()
    s = _take_string(ERS_Settings_GetSetting("performance", "maxworkercount", "0"))
    return something(tryparse(Int, strip(s)), 0)
end

"""
    effective_worker_count() -> Int

Worker pool size in effect: the requested count capped by the license.
"""
function effective_worker_count()
    _require_init()
    req = requested_worker_count()
    lic = Int(ERS_License_MaxJobSystemCores())
    req <= 0 && return lic
    return lic > 0 ? min(req, lic) : req
end

function _apply_worker_budget!(n::Integer)
    nn = max(Int(n), MIN_ERS_WORKERS)
    ERS_Settings_SetSetting("performance", "maxworkercount", string(nn))
    return nn
end

# ─────────────────────────────────────────────────────────────────────────────
# Random numbers from the current submodel's ERS generator
# ─────────────────────────────────────────────────────────────────────────────

rand_uniform01(sm::Ptr{Cvoid}) = ERS_SubModel_GenerateRandomDouble(sm, 0.0, 1.0)
rand_negexp(sm::Ptr{Cvoid}, mean::Real) = ERS_SubModelRandomProperties_DistributionFunctions_NegExp(sm, Cdouble(mean))
rand_uniform(sm::Ptr{Cvoid}, a::Real, b::Real) = ERS_SubModelRandomProperties_DistributionFunctions_Uniform(sm, Cdouble(a), Cdouble(b))
rand_triangular(sm::Ptr{Cvoid}, a::Real, b::Real, c::Real) =
    ERS_SubModelRandomProperties_DistributionFunctions_Triangular(sm, Cdouble(a), Cdouble(b), Cdouble(c))

# ─────────────────────────────────────────────────────────────────────────────
# TypeRegistry / TypeInfo reflection & ResourceComponent channels (Phase 1C)
# ─────────────────────────────────────────────────────────────────────────────

"""Built-in ERS `TypeInfo` field type tags matching `Ers::BuiltinType`."""
@enum BuiltinType::UInt32 begin
    BUILTIN_FLOAT32 = 0
    BUILTIN_BOOL    = 1
    BUILTIN_UINT8   = 2
    BUILTIN_INT32   = 3
    BUILTIN_UINT32  = 4
    BUILTIN_INT64   = 5
    BUILTIN_UINT64  = 6
    BUILTIN_ENTITY  = 7
    BUILTIN_LIST    = 8
    BUILTIN_STRING  = 9
    BUILTIN_VECTOR2 = 10
    BUILTIN_VECTOR3 = 11
    BUILTIN_VECTOR4 = 12
    BUILTIN_COLOR   = 13
end

"""Metadata for a single field reflected from ERS `TypeInfo`."""
struct ReflectedField
    name      :: String
    type_name :: String
    type_id   :: UInt32
    offset    :: Int
    read_only :: Bool
end

"""Full struct schema reflected from ERS `TypeRegistry` / `TypeInfo`."""
struct ReflectedTypeInfo
    name         :: String
    type_id      :: UInt32
    component_id :: UInt32
    size         :: Int
    fields       :: Vector{ReflectedField}
end

"""Map a Julia `isbits` field type to the matching `ERS.BuiltinType`."""
function julia_type_to_ers_builtin(::Type{T})::BuiltinType where {T}
    T === Float32 && return BUILTIN_FLOAT32
    T === Float64 && return BUILTIN_FLOAT32
    T === Bool    && return BUILTIN_BOOL
    T === UInt8   && return BUILTIN_UINT8
    (T === Int32 || T === Int16)   && return BUILTIN_INT32
    (T === UInt32 || T === UInt16) && return BUILTIN_UINT32
    T === Int64   && return BUILTIN_INT64
    T === UInt64  && return BUILTIN_UINT64
    T <: NTuple{2, <:Real} && return BUILTIN_VECTOR2
    T <: NTuple{3, <:Real} && return BUILTIN_VECTOR3
    T <: NTuple{4, <:Real} && return BUILTIN_COLOR
    throw(ArgumentError("Unsupported Julia field type $T for ERS TypeInfo registration"))
end

@inline _cstr_readonly(p::Ptr{UInt8})::String = p == C_NULL ? "" : unsafe_string(p)

const _REGISTERED_ERS_TYPES = String[]
const _REGISTERED_ERS_TYPES_LOCK = ReentrantLock()

function registered_ers_type_names()::Vector{String}
    lock(_REGISTERED_ERS_TYPES_LOCK) do
        return copy(_REGISTERED_ERS_TYPES)
    end
end

function _record_registered_ers_type!(name::AbstractString)
    sname = String(strip(name))
    isempty(sname) && return
    lock(_REGISTERED_ERS_TYPES_LOCK) do
        if !(sname in _REGISTERED_ERS_TYPES)
            push!(_REGISTERED_ERS_TYPES, sname)
        end
    end
end

"""
    register_type_info!(T; name = string(nameof(T)), read_only_fields = Set{Symbol}()) -> Ptr{Cvoid}

Register struct `T` with ERS `TypeRegistry` and attach field metadata via `ERS_TypeInfo_AddField`.
Returns the existing `TypeInfo` pointer immediately if `name` is already registered.
"""
function register_type_info!(
    ::Type{T};
    name::AbstractString = string(nameof(T)),
    read_only_fields::AbstractSet{Symbol} = Set{Symbol}(),
)::Ptr{Cvoid} where {T}
    _require_init()
    existing = ERS_TypeRegistry_GetTypeByName(name)
    if existing != C_NULL
        _record_registered_ers_type!(name)
        return existing
    end
    ti = ERS_TypeRegistry_RegisterStruct(name)
    ti == C_NULL && error("ERS_TypeRegistry_RegisterStruct failed for '$name'")
    for i in 1:fieldcount(T)
        fn = fieldname(T, i)
        ft = fieldtype(T, i)
        bt = UInt32(julia_type_to_ers_builtin(ft))
        off = Csize_t(fieldoffset(T, i))
        ro = fn in read_only_fields
        ERS_TypeInfo_AddField(ti, String(fn), bt, off, ro)
    end
    _record_registered_ers_type!(name)
    return ti
end

"""
    reflect_type_info(ti_ptr::Ptr{Cvoid}) -> Union{Nothing, ReflectedTypeInfo}
    reflect_type_info(name::AbstractString) -> Union{Nothing, ReflectedTypeInfo}

Inspect an ERS `TypeInfo` pointer (or registered struct name) through the C ABI.
"""
function reflect_type_info(ti_ptr::Ptr{Cvoid})::Union{Nothing, ReflectedTypeInfo}
    _require_init()
    ti_ptr == C_NULL && return nothing
    tname = _cstr_readonly(ERS_TypeInfo_Get_Name(ti_ptr))
    tid = ERS_TypeInfo_Get_ID(ti_ptr)
    cid = ERS_TypeInfo_Get_ComponentID(ti_ptr)
    sz = Int(ERS_TypeInfo_Get_Size(ti_ptr))
    nf = Int(ERS_TypeInfo_Fields_Count(ti_ptr))
    fields = Vector{ReflectedField}(undef, nf)
    for i in 1:nf
        f_ptr = ERS_TypeInfo_Get_Field(ti_ptr, Csize_t(i - 1))
        fname = _cstr_readonly(ERS_TypeInfo_Field_Get_Name(f_ptr))
        ft_ptr = ERS_TypeInfo_Field_Get_TypeInfo(f_ptr)
        ft_name = ft_ptr == C_NULL ? "unknown" : _cstr_readonly(ERS_TypeInfo_Get_Name(ft_ptr))
        ft_id = ft_ptr == C_NULL ? UInt32(0) : ERS_TypeInfo_Get_ID(ft_ptr)
        foff = Int(ERS_TypeInfo_Field_Get_Offset(f_ptr))
        fro = ERS_TypeInfo_Field_Get_ReadOnly(f_ptr)
        fields[i] = ReflectedField(fname, ft_name, ft_id, foff, fro)
    end
    return ReflectedTypeInfo(tname, tid, cid, sz, fields)
end

function reflect_type_info(name::AbstractString)::Union{Nothing, ReflectedTypeInfo}
    _require_init()
    return reflect_type_info(ERS_TypeRegistry_GetTypeByName(name))
end

"""
    resource_channel_counts(sm::Ptr{Cvoid}, entity::Integer) -> Union{Nothing, NamedTuple{(:inputs, :outputs), Tuple{Int, Int}}}

Return input/output channel counts from an ERS entity's `ResourceComponent`, or `nothing` if absent.
"""
function resource_channel_counts(sm::Ptr{Cvoid}, entity::Integer)
    _require_init()
    (sm == C_NULL || entity == 0) && return nothing
    tid = ERS_ResourceComponent_TypeId()
    p = ERS_SubModel_GetComponent(sm, EntityID(entity), tid)
    p == C_NULL && return nothing
    n_in = Int(ERS_ResourceComponent_GetNumInputChannels(p))
    n_out = Int(ERS_ResourceComponent_GetNumOutputChannels(p))
    return (inputs = n_in, outputs = n_out)
end

end # module ERS
