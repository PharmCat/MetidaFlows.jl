
# Main executing
# :clean, :dirty, :executing, :failed
"""
    execute!(model::Workflow, id::Int; settings::ExecuteSettings = ExecuteSettings(),
             throw_error::Bool = false)
 
Execute workflow node.
 
Main workflow execution entry point.
 
# Execution Stages
0. Report the start through `settings.on_start`, if there is one.
1. Initialize per-run execution state and logs.
2. Optionally detect recursive cyclic execution.
3. Skip execution for nodes already marked `:clean`.
4. Mark node as `:executing`.
5. Optionally execute upstream dependencies recursively.
6. Validate node structure and execution readiness.
7. Validate node settings.
8. Increment `exec_n` and execute node implementation via [`execute_unsafe!`](@ref).
9. Validate execution result.
10. Store execution state (`ready_ports`).
11. Propagate outputs downstream through input buffers.
12. Clear the consumers' buffers of the output ports this execution did *not*
    publish, so "nothing was produced" cannot be read as the value of the
    previous turn. See [`invalidate_unpublished!`](@ref).
13. Optionally invalidate downstream nodes.
14. Mark node as `:clean`.
15. Release the producer of every `handover` input the body actually took, so
    the value lives in one place only. See [`release_taken!`](@ref).
16. Report the finish through `settings.on_finish`, if there is one.

The last two stages are reached on every way out of the call, stages 2, 3, 6,
7, 9 and a raising node included, and also when `throw_error` lets the
exception through.
 
# Arguments
- `settings`: per-call execution flags, see [`ExecuteSettings`](@ref).
- `throw_error`: rethrow an exception raised by [`execute_unsafe!`](@ref)
  after the node status and the log record have been written. With the
  default `false` the error is swallowed and reported through the status and
  `model.log`.
 
# Returns
Vector of output port labels (`Vector{Symbol}`) produced during execution, or
an empty vector when the node was skipped, rejected by validation or failed.
 
The vector is not copied: for a `:clean` node it is the stored `ready_ports`
state, and otherwise it is whatever [`execute_unsafe!`](@ref) returned. Treat
the result as read-only.
 
# Status after the call
`:clean` on success, otherwise `:invalid_node`, `:invalid_settings`,
`:invalid_result` or `:failed`.
 
# Example
```julia
execute!(w, id)                                                    # parents pulled in
execute!(w, id; settings = ExecuteSettings(; execute_upstream = false))
execute!(w, id; throw_error = true)
```
"""
function execute!(model::Workflow, id::Int; settings::ExecuteSettings = ExecuteSettings(), throw_error::Bool = false)
    return execute_node!(model, getnode(model, id), id, settings, throw_error)
end

#  Пуск обратного вызова о событии исполнения. Отдельный метод на `nothing`:
#  в выключенном состоянии от события не остаётся ни ветвления, ни сборки
#  самого события, потому что аргументы для него считаются уже внутри.
_fire_event(::Workflow, ::Nothing, ::Int, node) = nothing
function _fire_event(model::Workflow, cb, id::Int, node)
    ev = NodeExecutionEvent(id, model.run_id, getstatus(node), getstate(node, :exec_n))
    ver = model.ver
    try
        cb(ev)
    catch e
        log!(model, LogMsg(:error,
            "Execution event callback failed on node (id: $(id)): $(e)"))
    end
    #  Правка графа из обратного вызова обесценивает кешированный порядок
    #  обхода посреди прогона. Отменить её нельзя, поэтому сообщаем.
    if model.ver != ver
        log!(model, LogMsg(:error,
            "Execution event callback edited the graph on node (id: $(id)): " *
            "version $(ver) -> $(model.ver). The rest of this run is not trustworthy."))
    end
    return nothing
end

#  Событие начала выдаётся на входе, до проверки на `:clean` и до валидации,
#  а событие завершения — из `finally`, поэтому оно приходит на всех семи
#  выходах, включая `rethrow` при `throw_error = true`. Тело вынесено в
#  отдельную функцию, чтобы барьер функции остался на нём.
function execute_node!(model::Workflow, node::N, id::Int,
                       settings::ExecuteSettings, throw_error::Bool) where N <: AbstractDataNode
    _fire_event(model, settings.on_start, id, node)
    #  Что лежало в забирающих входах до тела: по разнице движок узнаёт, что
    #  узел действительно забрал значение, и освобождает того, кто его отдал.
    #  Из `finally`, поэтому забор засчитывается и когда тело упало после него.
    filled = handover_filled(node)
    try
        return _execute_node_body!(model, node, id, settings, throw_error)
    finally
        release_taken!(model, node, id, filled)
        _fire_event(model, settings.on_finish, id, node)
    end
end

# check execute_unsafe! should be Union{Tuple{Vararg{Symbol}}, AbstractVector{Symbol}}
check_execute_unsafe_type(::Union{Tuple{Vararg{Symbol}}, AbstractVector{Symbol}}) = true
check_execute_unsafe_type(::Any) = error("Wrong execute_unsafe! output")

#  БАРЬЕР ФУНКЦИИ. Узел достаётся из `Dict{Int, DataNode}`, то есть приходит
#  абстрактно типизированным, и в теле ниже к его полям обращаются много раз.
#  Передача узла аргументом даёт компиляции его конкретный тип: один
#  динамический диспатч на входе вместо поиска поля на каждое обращение.
#  Аргументы позиционные — кварг в горячем пути собирает NamedTuple.
function _execute_node_body!(model::Workflow, node::N, id::Int,
                       settings::ExecuteSettings, throw_error::Bool) where N <: AbstractDataNode
    if getstate(node, :execution_id) != model.run_id
        empty!(getstate(node, :log))
        setstate!(node, :execution_id, model.run_id)
    end

    if settings.check_cyclic
        # Это обнаружит цикл только при повторном заходе в тот же узел в рамках одного вызова. 
        # Не является настоящей защитой от циклов (реализовано в scheduler!)
        if getstatus(node) == :executing
            @warn "Ring detected"
            return Symbol[]
        end
    end
    #
    if getstatus(node) == :clean
        # clean node - no need for executing
        return getstate(node, :ready_ports)
    end
    #
    # need to catch errors...
    setstatus!(node, :executing)
    # Check and execute parent nodes
    # execute_upstream should bu use carefully
    if settings.execute_upstream
        if length(model.nodes) > 1000 @warn "A large number of nodes (nodes count = $(length(model.nodes))) can cause stack overflow." end
        parents = get_parents(model, id)
        for (k,p) in parents
            execute!(model, p; settings = settings, throw_error = throw_error)
        end
    end
    # Check is valid 
    if !execution_node_validation(node, settings.check_input_buffer)
        setstatus!(node, :invalid_node)
        return Symbol[]
    end
    if !validate_settings(node)
        setstatus!(node, :invalid_settings)
        return Symbol[]
    end
    # Execute node
    ready_ports = try 
        node.state.exec_n += 1
        rp = execute_unsafe!(node)
        check_execute_unsafe_type(rp)
        # Post-execution validation
        if !validate_result(node)
            setstatus!(node, :invalid_result)
            return Symbol[]
        end
        rp
    catch e
        setstatus!(node, :failed)
        # Log error
        log!(model, LogMsg(:error, "Node (id: $(getid(node))) execution failed: $(e)"))
        if throw_error
            rethrow(e)
        end
        return Symbol[]
    end
    
    # Save state ready_ports
    setreadyports!(node, ready_ports)
    # push outputs for each ready port
    push_buffer!(model, id)
    #  снять с потребителей значения тех портов, в которые на этом исполнении не публиковали, иначе "нет значения" не отличить от значения прошлого витка
    invalidate_unpublished!(model, id, ready_ports)
    # Invalidate children
    if settings.invalidate_downstream
        children = get_children(model, id)
        for (op, c, ip) in children
            invalidate_downstream!(model, c)
        end
    end
    #  Отданные порты: значение уже в буфере потребителя, и держать его ещё
    #  и здесь нельзя — потребитель вправе править его на месте.
    setstatus!(node, :clean)
    return ready_ports # no probleb wit state because setstatus! copy ready_ports to state
end
"""
    execute_unsafe!(node::AbstractDataNode)
 
Low-level node execution interface.
 
This function contains node-specific execution logic. The default
implementation throws an error and must be specialized for every executable
node type.
 
Read inputs with [`getinputdata`](@ref) - or with
[`take!`](@ref take!(::AbstractDataNode, ::Symbol)) on an input declared
`handover`, which also hands the node ownership of what it reads - write
results with [`setdata!`](@ref) and return the vector of output port labels that were
produced. That vector is the contract with the engine: it is stored as the
`ready_ports` state and only connections leaving these ports are refreshed by
[`push_buffer!`](@ref). Returning a subset of the output ports is allowed.

# The returned labels are taken on trust
Name only what you actually wrote. A label you did not publish - or one that
is not an output port at all - is **not** reported: the node ends `:clean`,
and a consumer of that port silently gets nothing, because the connection was
refreshed from a port that holds no new value. The symptom appears one node
downstream, which is a long way from the typo.

The vector itself is checked, though: returning a bare `Symbol` instead of a
`Vector{Symbol}` raises inside the engine and leaves the node `:executing`.

[`setreadyports!`](@ref) is the way to be told instead: it checks each label
against the spec, raises on a wrong one where the engine can still mark the
node `:failed`, and returns the node's own vector, so a node that publishes
the same ports every time allocates nothing after its first execution.
 
# Example
```julia
struct Doubler <: AbstractNodeType end
 
function MetidaFlows.execute_unsafe!(node::DataNode{Doubler})
    x = getinputdata(node, :in)
    setdata!(node, :out, 2x)
    return [:out]
end
```
 
# Notes
Errors raised here are caught by [`execute!`](@ref), which marks the node
`:failed` and appends an `:error` record to `workflow.log`.
"""
function execute_unsafe!(node::AbstractDataNode)
    error("Node type undefined")
end