// Frame-boundness - whether a value of a type may borrow bindings of a call frame (RFC-048).
//
// A capturing closure holds references to the bindings it captures, and a FLang-convention function
// value borrows the closure it was made from, so both are frame-bound; an aggregate holding one by
// value is too, and so is an instance with one among its type arguments, since a container keeps
// its elements behind a pointer its fields do not type. References are leaves: a reference shares
// storage rather than holding it, and how long that storage lives is the programmer's (spec 3.6). A
// C function value is a code pointer and borrows nothing. A type variable is a leaf: inside a
// generic body a value of a parameter type comes from the caller, which checks where it goes.
//
// Type arguments can lead back to the nominal being walked (`Node(List(Node))`); its fields add
// nothing on the way back, since whatever in them makes it frame-bound is found on the first visit.
// An answer reached across such a cut is provisional unless it is true, so only those are memoized.

import std.collections.dict
import std.collections.list
import std.option

import flang_typer.inference_results
import flang_typer.interner
import flang_typer.nominal_registry
import flang_typer.type

pub fn is_frame_bound_ty(
    it: &TypeInterner,
    reg: &NominalRegistry,
    closures: &Dict(NominalId, ClosureSig),
    memo: &Dict(Ty, bool),
    ty: Ty,
) bool {
    let w = FbWalk {
        it = it,
        reg = reg,
        closures = closures,
        memo = memo,
        visiting = list(0),
        cuts = 0,
    }
    defer w.visiting.deinit()
    return walk(&w, ty)
}

type FbWalk = struct {
    it: &TypeInterner
    reg: &NominalRegistry
    closures: &Dict(NominalId, ClosureSig)
    memo: &Dict(Ty, bool)
    visiting: List(NominalId)
    cuts: usize
}

fn walk(w: &FbWalk, ty: Ty) bool {
    return w.it.node(ty) match {
        NFunc(f) => f.conv == FnConv.ConvFlang
        NArray(arr) => walk(w, arr.elem)
        NTuple(span) => walk_span(w, span)
        NRecord(rec) => walk_span(w, rec.tys)
        NNominal(nn) => walk_nominal(w, ty, &nn)
        _ => false
    }
}

fn walk_span(w: &FbWalk, span: ChildSpan) bool {
    for i in 0..span.len {
        if walk(w, w.it.child_at(span, i)) {
            return true
        }
    }
    return false
}

fn walk_nominal(w: &FbWalk, ty: Ty, nn: &NNominalNode) bool {
    const known = w.memo.get(ty)
    if known.is_some() {
        return known.unwrap()
    }
    if w.visiting.contains(nn.id) {
        w.cuts = w.cuts + 1
        return false
    }
    const cuts = w.cuts
    w.visiting.push(nn.id)
    const found = w.closures.get_ref(nn.id).is_some() or walk_span(w, nn.args)
        or w.reg.get(nn.id).* match {
        NomStruct(sd) => walk_struct(w, ty, &sd, nn)
        NomEnum(ed) => walk_enum(w, ty, &ed, nn)
    }
    const _v = w.visiting.pop()
    if found or w.cuts == cuts {
        w.memo.set(ty, found)
    }
    return found
}

fn walk_struct(w: &FbWalk, ty: Ty, sd: &StructDef, nn: &NNominalNode) bool {
    let subst = w.reg.instance_subst(ty, sd.type_params, sd.assoc_params, nn.args, w.it)
    defer subst.deinit()
    for i in 0..sd.fields.len {
        if walk(w, w.it.substitute(sd.fields[i].ty, &subst)) {
            return true
        }
    }
    return false
}

fn walk_enum(w: &FbWalk, ty: Ty, ed: &EnumDef, nn: &NNominalNode) bool {
    let subst = w.reg.instance_subst(ty, ed.type_params, ed.assoc_params, nn.args, w.it)
    defer subst.deinit()
    for vi in 0..ed.variants.len {
        for pi in 0..ed.variants[vi].payloads.len {
            if walk(w, w.it.substitute(ed.variants[vi].payloads[pi], &subst)) {
                return true
            }
        }
    }
    return false
}
