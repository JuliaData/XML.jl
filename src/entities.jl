#-----------------------------------------------------------------------------# internal general entities
# XML 1.0 §4.4: a reference to a general entity declared in the internal subset is *included* —
# its replacement text is processed in place of the reference. §5.1 makes that a requirement of
# non-validating processors too, so the readers need the declarations the internal subset carries.
#
# Replacement text is built per §4.5: character references resolve when the declaration is read,
# general-entity references are BYPASSED and expand at each use. That distinction is what
# `markup` below turns on — `&#60;` in a declaration is already a `<` and can open an element,
# while `&e;` is still a reference.

# What the declarations of a document have made the readers read so far, against the size of
# the document itself: the counter the bounds of inclusion check (see `_charge!`).
mutable struct _Budget
    const doc::Int64                 # bytes of the document
    read::Int64                      # bytes of replacement text read so far
end
_Budget(doc::Integer) = _Budget(Int64(doc), Int64(0))

"""
The general entities a document's internal subset declares, with the one bit that decides how
inclusion can be implemented: `markup` is true when some replacement text, once character
references resolve and nested references expand, carries a `<`. Without it every reference is a
text substitution; with it, inclusion has to produce structure. `budget` is the document's, which
every inclusion draws on.
"""
struct InternalEntities
    values::Dict{String, String}   # name => replacement text, first declaration binding (§4.2)
    markup::Bool
    budget::_Budget
end

Base.isempty(e::InternalEntities) = isempty(e.values)

# Character references resolve into the replacement text at declaration time (§4.5); general
# references do not. `&#60;` therefore counts as markup where `&lt;` does not — the latter is a
# predefined entity, bypassed like any other reference and reported as a literal `<` in a value.
const _CHARREF_RE = r"&#(?:[0-9]+|[xX][0-9a-fA-F]+);"

_resolve_charrefs(v::AbstractString) = occursin('&', v) ? replace(v, _CHARREF_RE => _unescape_entity) : v

# Whether the prolog may hold a DOCTYPE, decided without producing a token. Before the DOCTYPE
# or the root element a prolog admits only white space, the XML declaration, comments and
# processing instructions (§2.8), so three forms and a byte search over each settle it.
#
# The answer only decides whether `_doctype_body` is worth running, and the two costs are not
# symmetric: saying yes wrongly wastes a prolog walk, saying no wrongly leaves entities
# unexpanded with nothing to show for it. So `false` is returned only on positive knowledge —
# the root element was reached — and anything unrecognised defers to the tokenizer. A
# differential test pins the pair over every fixture on disk.
#
# Each form ends where the tokenizer ends it. The end of a comment and of an instruction is
# searched after their opening, which in `<!-->` and in `<?>` already holds what ends one.
# The XML declaration is read past its values, which may hold `?>` (`_xml_declaration_end`).
# And an end tag is not the root element: what follows it is left to the tokenizer.
@inline function _has_doctype(s::AbstractString)
    n = ncodeunits(s)
    i = 1
    startswith(s, '\ufeff') && (i = nextind(s, 1))
    @inbounds while i <= n
        b = codeunit(s, i)
        if b == UInt8(' ') || b == UInt8('\n') || b == UInt8('\t') || b == UInt8('\r')
            i += 1
            continue
        end
        b == UInt8('<') || return true               # not a prolog we recognise: let it decide
        i + 1 > n && return false
        c = codeunit(s, i + 1)
        if c == UInt8('?')                           # the XML declaration, or a PI
            stop = _is_xml_declaration(s, i, n) ? _xml_declaration_end(s, i + 5, n) : 0
            if stop == 0                             # an instruction, or no such end
                j = findnext("?>", s, i + 2)
                j === nothing && return false
                stop = last(j)
            end
            i = stop + 1
        elseif c == UInt8('!')
            if i + 3 <= n && codeunit(s, i + 2) == UInt8('-') && codeunit(s, i + 3) == UInt8('-')
                j = findnext("-->", s, i + 4)        # a comment
                j === nothing && return false
                i = last(j) + 1
            else
                return true                          # `<!DOCTYPE`, or something only the tokenizer reads
            end
        elseif c == UInt8('/')
            return true                              # an end tag: the tokenizer reads on
        else
            return false                             # the root element: the prolog is over
        end
    end
    false
end

# Whether the `<?` at byte `i` opens the XML declaration: its target is `xml`, in that case
# and no other, as for the tokenizer.
@inline _is_xml_declaration(s::AbstractString, i::Int, n::Int) =
    i + 4 <= n && codeunit(s, i + 2) == UInt8('x') && codeunit(s, i + 3) == UInt8('m') &&
    codeunit(s, i + 4) == UInt8('l') &&
    (i + 5 > n || !XMLTokenizer.is_name_byte(codeunit(s, i + 5)))

# The index of the `>` that ends an XML declaration, searched from byte `k`, or 0 when none
# is found. The tokenizer reads each value to its closing quote, so a `?>` inside a value
# does not end the declaration. Where none is found, as when its quotes do not match, the
# tokenizer stops on an error whatever the probe answers, and the probe goes on from the
# first `?>`.
function _xml_declaration_end(s::AbstractString, k::Int, n::Int)
    @inbounds while k <= n
        b = codeunit(s, k)
        if b == UInt8('"') || b == UInt8('\'')
            k += 1
            while k <= n && codeunit(s, k) != b
                k += 1
            end
        elseif b == UInt8('?') && k < n && codeunit(s, k + 1) == UInt8('>')
            return k + 1
        end
        k += 1
    end
    0
end

# The prolog is walked, not the document: a DOCTYPE precedes the root element, so tokenizing
# stops at the first open tag. A document without one costs that walk and nothing more.
function _doctype_body(xml::AbstractString)
    st = XMLTokenizer.tokenize(xml, 1)
    while true
        r = iterate(st)
        r === nothing && return nothing
        tok, _ = r
        k = tok.kind
        k === XMLTokenizer.TokenKinds.DOCTYPE_CONTENT && return XMLTokenizer.raw(tok, xml)
        k === XMLTokenizer.TokenKinds.OPEN_TAG && return nothing
    end
end

# The declarations of the internal subset that the readers use, read in document order:
# `<!ENTITY name "value">` and `<!ATTLIST element …>`, the first declaration of a name binding
# (§4.2, §3.3). A reference to an internal parameter entity between two declarations is included
# (§4.4.8): the declarations its replacement text carries are read where the reference stands. A
# reference to one the processor has not read — external, or never declared — triggers §5.1's
# cutoff: the declarations that follow must not be used, unless the document is standalone,
# where they must. XML.jl reads no external parameter entity.

# What an ATTLIST declares for one attribute of an element: whether its values are reduced (a
# type other than CDATA, §3.3.3), and the text written for it when a tag leaves it out (§3.3.2).
struct _DeclaredAttr
    name::String
    normalize::Bool
    supplied::Union{Nothing, String}
end

# What `:strict` needs from the subset beyond what the readers use (§4.1, §3.1): whether a
# parameter-entity reference stands between two declarations, the general entities in the order
# they are declared, the external and unparsed ones apart, and each default value with the
# number of general entities declared before it.
mutable struct _StrictRecord
    pe_refs::Bool
    const order::Dict{String, Int}           # general entity => rank, first declaration binding
    const external::Set{String}
    const unparsed::Set{String}
    const defaults::Vector{Tuple{String, String, String, Int}}   # element, attribute, literal, rank
end
_StrictRecord() = _StrictRecord(false, Dict{String, Int}(), Set{String}(), Set{String}(),
                                Tuple{String, String, String, Int}[])

# What the reading of a DOCTYPE's declarations records, and where it stands.
mutable struct _DoctypeRecord
    const entities::Dict{String, String}     # general entities: name => replacement text
    const parameters::Dict{String, String}   # internal parameter entities: name => replacement text
    const attributes::Dict{String, Vector{_DeclaredAttr}}   # element => its attributes, in order
    const standalone::Bool
    const including::Vector{String}          # parameter entities being included, outermost first
    const budget::_Budget                    # what the subset's inclusions have read
    cut::Bool                                # §5.1's cutoff has been reached
    const strict::Union{Nothing, _StrictRecord}   # filled only when `:strict` reads the subset
end

function _doctype_record(body::AbstractString, standalone::Bool = false,
                         strict::Union{Nothing, _StrictRecord} = nothing,
                         budget::_Budget = _Budget(ncodeunits(body)))
    findfirst('[', body) === nothing && return nothing
    # §2.11 normalizes the internal subset with the rest of the document, before parsing:
    # the literal texts of its declarations have their line ends normalized, and only a
    # character reference gives a CR.
    s = _findbyte(body, UInt8('\r'), 1) === nothing ? String(body) :
        _rewrite_content_eol(body)
    lb = findfirst('[', s)
    r = _DoctypeRecord(Dict{String, String}(), Dict{String, String}(),
                       Dict{String, Vector{_DeclaredAttr}}(), standalone, String[], budget,
                       false, strict)
    _read_doctype_declarations!(r, s, nextind(s, lb), true)
    r
end

# The first declaration of an attribute binds, type and default together, even when it supplies
# nothing (§3.3).
function _declare_attributes!(r::_DoctypeRecord, element::String, defs::Vector{_AttDef})
    declared = get!(() -> _DeclaredAttr[], r.attributes, element)
    for d in defs
        any(a -> a.name == d.name, declared) && continue
        supplied = d.literal === nothing ? nothing :
                   _supplied_text(d.literal, r.entities, d.tokenized, r.budget)
        push!(declared, _DeclaredAttr(d.name, d.tokenized, supplied))
    end
end

# The text written for a supplied attribute: its default value with the references to entities
# declared so far — before the ATTLIST — included as in an attribute value (§4.4.5), and its
# quotes written as character references, so that it can stand between double quotes. Character
# references and the five predefined entities stay as written, for the readers to decode. A
# value of a type other than CDATA is written reduced, as a value written in a tag is (§3.3.3).
function _supplied_text(literal::String, entities::Dict{String, String}, tokenized::Bool,
                        budget::_Budget)
    io = IOBuffer()
    ents = InternalEntities(entities, false, budget)
    if tokenized
        _write_reduced!(io, literal, ents, UInt8('"'), 1)
    else
        _expand_refs!(io, literal, ents, 1, true)
    end
    String(take!(io))
end

# Reads the declarations of `s` from `pos`: those of the internal subset itself, up to its
# `]` (`until_bracket`), or those of the replacement text of a parameter entity, to its end.
function _read_doctype_declarations!(r::_DoctypeRecord, s::String, pos::Int,
                                     until_bracket::Bool)
    n = ncodeunits(s)
    while pos <= n && !r.cut
        pos = _dtd_skip_ws(s, pos)
        pos > n && break
        c = s[pos]
        if c == ']' && until_bracket
            break
        elseif c == '%'
            name, np = _dtd_read_name(s, nextind(s, pos))
            pos = np <= n && s[np] == ';' ? nextind(s, np) : np
            r.strict === nothing || (r.strict.pe_refs = true)
            text = get(r.parameters, name, nothing)
            if text === nothing
                r.standalone || (r.cut = true)          # §5.1: an entity the processor has not read
            else
                name in r.including && error("not well-formed: parameter entity `%$name;` refers to " *
                    "itself (XML 1.0 well-formedness constraint: No Recursion), through " *
                    join([r.including; name], " -> "))
                length(r.including) >= _MAX_ENTITY_DEPTH &&
                    error("entity expansion exceeded $(_MAX_ENTITY_DEPTH) levels of nesting")
                _charge!(r.budget, ncodeunits(text))
                push!(r.including, name)
                _read_doctype_declarations!(r, text, 1, false)
                pop!(r.including)
            end
        elseif c == '<' && startswith(SubString(s, pos), "<!--")
            # A comment's text is free (§2.5): a quote in it opens no literal, and a `>` in it
            # ends nothing, so it is stepped over to its own `-->`
            stop = findnext("-->", s, pos + 4)
            stop === nothing && break
            pos = last(stop) + 1
        elseif c == '<' && startswith(SubString(s, pos), "<?")
            # and so is a processing instruction's (§2.6), to its `?>`; `:strict` checks its
            # target as in the document: a Name other than `xml`, then white space or `?>`
            stop = findnext("?>", s, pos + 2)
            stop === nothing && break
            r.strict === nothing || _check_subset_pi(s, pos + 2, first(stop))
            pos = last(stop) + 1
        elseif c == '<' && startswith(SubString(s, pos), "<!ENTITY")
            start = pos
            decl, pos = _dtd_parse_entity(s, pos + ncodeunits("<!ENTITY"))
            # the replacement text is the literal with its character references resolved (§4.5);
            # an entity declared external has none, and for a parameter entity it is not read
            table = decl.parameter ? r.parameters : r.entities
            if decl.value !== nothing && !haskey(table, decl.name)
                table[decl.name] = _resolve_charrefs(decl.value)  # §4.2: the first declaration binds
            end
            r.strict === nothing || decl.parameter || _record_entity!(r.strict, decl, s, start, pos)
        elseif c == '<' && startswith(SubString(s, pos), "<!ATTLIST")
            start = pos
            element, defs, pos = _read_attlist(s, pos + ncodeunits("<!ATTLIST"))
            # a declaration the reader skips does not follow rule [52]: ignored whole below
            # `:strict`, refused at `:strict`
            defs === nothing && r.strict !== nothing &&
                _malformed_attlist(SubString(s, start, prevind(s, min(pos, ncodeunits(s) + 1))))
            defs === nothing || _declare_attributes!(r, element, defs)
            if r.strict !== nothing && defs !== nothing
                rank = length(r.strict.order)
                for d in defs
                    d.literal === nothing ||
                        push!(r.strict.defaults, (element, d.name, d.literal, rank))
                end
            end
        elseif c == '<'
            pos = _dtd_skip_to_close(s, pos)                      # ELEMENT / NOTATION
        else
            pos = nextind(s, pos)
        end
    end
    pos
end

# Whether the XML declaration says `standalone="yes"` (§2.9). It is the prolog's first construct,
# so the first tokens settle it.
function _declares_standalone(xml::AbstractString)
    st = XMLTokenizer.tokenize(xml, 1)
    r = iterate(st)
    (r === nothing || r[1].kind !== XMLTokenizer.TokenKinds.XML_DECL_OPEN) && return false
    standalone = false
    for tok in st
        k = tok.kind
        k === XMLTokenizer.TokenKinds.XML_DECL_CLOSE && break
        if k === XMLTokenizer.TokenKinds.ATTR_NAME
            standalone = XMLTokenizer.raw(tok, xml) == "standalone"
        elseif k === XMLTokenizer.TokenKinds.ATTR_VALUE && standalone
            return XMLTokenizer.attr_value(tok, xml) == "yes"
        end
    end
    false
end

# A reference to a general entity, its name read as the tokenizer reads names: every non-ASCII
# character is a name character (§2.3).
const _GENREF_RE = r"&([A-Za-z_:[:^ascii:]][A-Za-z0-9._:[:^ascii:]-]*);"

# Well-formedness constraint "No Recursion" — a cycle is a termination hazard, refused at
# every `wellformed` level.
# The same walk answers whether any reachable replacement text carries a `<`.
#
# The walk starts from each name in order, and follows the references of a replacement text
# from left to right. It keeps its own stack: `chain`, the names from the entity it started
# at to the one it reads, and `resume`, where the search goes on in the text of each. A
# chain of n entities thus costs memory in proportion to n, with no call nested in another.
function _check_and_scan(values::Dict{String, String})
    markup = false
    state = Dict{String, Int}()   # 0 = visiting, 1 = done
    chain = String[]
    resume = Int[]
    for start in _sorted_names(collect(keys(values)))
        haskey(state, start) && continue
        push!(chain, start); push!(resume, 1)
        state[start] = 0
        occursin('<', values[start]) && (markup = true)
        while !isempty(chain)
            name = chain[end]
            m = match(_GENREF_RE, values[name], resume[end])
            if m === nothing
                state[name] = 1
                pop!(chain); pop!(resume)
                continue
            end
            resume[end] = m.offset + ncodeunits(m.match)
            ref = m.captures[1]
            (ref in _PREDEFINED || !haskey(values, ref)) && continue
            seen = get(state, ref, -1)
            seen == 1 && continue
            push!(chain, ref)
            seen == 0 && error("not well-formed: entity `$ref` refers to itself (XML 1.0 ",
                               "well-formedness constraint: No Recursion), through ",
                               join(chain, " -> "))
            push!(resume, 1)
            state[ref] = 0
            occursin('<', values[ref]) && (markup = true)
        end
    end
    markup
end

# Names in order, by a merge sort, which is bounded whatever the names. Julia's default sort
# is not: see `_check_unique_names`.
_sorted_names(names::AbstractVector) = sort!(names; alg = MergeSort)

"""
    _declarations(xml) -> Union{Nothing, _Declarations}

What the document's internal subset declares that the entry rewrite applies: its general
entities, and the attributes that ask for work, by element — a value to supply or to reduce.
`nothing` when it declares neither, the case that must cost nothing beyond the prolog walk.
`cr` says whether the document holds a CR: the rewrite then normalizes the line ends of each
span that it copies, and copies a document without one as it stands.
"""
struct _Declarations
    entities::Union{Nothing, InternalEntities}
    attributes::Union{Nothing, Dict{String, Vector{_DeclaredAttr}}}
    budget::_Budget
    cr::Bool
end

function _declarations(xml::AbstractString)
    _has_doctype(xml) || return nothing
    body = _doctype_body(xml)
    body === nothing && return nothing
    budget = _Budget(ncodeunits(xml))
    r = _doctype_record(body, _declares_standalone(xml), nothing, budget)
    r === nothing && return nothing
    ents = isempty(r.entities) ? nothing :
           InternalEntities(r.entities, _check_and_scan(r.entities), budget)
    attrs = _working_attributes(r.attributes)
    ents === nothing && attrs === nothing && return nothing
    _Declarations(ents, attrs, budget, _findbyte(xml, UInt8('\r'), 1) !== nothing)
end

# The declared attributes that ask for work; an attribute declared CDATA with no default asks
# for none, and an element left with none is dropped, so that a walk looks up only what counts.
function _working_attributes(declared::Dict{String, Vector{_DeclaredAttr}})
    out = nothing
    for (element, attrs) in declared
        work = filter(a -> a.normalize || a.supplied !== nothing, attrs)
        isempty(work) && continue
        out === nothing && (out = Dict{String, Vector{_DeclaredAttr}}())
        out[element] = work
    end
    out
end

"""
    _internal_entities(xml) -> Union{Nothing, InternalEntities}

The general entities the document's internal subset declares, or `nothing` when it declares
none.
"""
_internal_entities(xml::AbstractString) = (d = _declarations(xml); d === nothing ? nothing : d.entities)

#-----------------------------------------------------------------------------# inclusion (§4.4.2)
# Nested declarations amplify without any cycle — ten entities each naming the previous one ten
# times reach 10^10 bytes at depth ten — so the No Recursion constraint is not enough and expansion carries
# its own bounds. All are refused at every `wellformed` level: an unbounded expansion is a
# termination hazard, not a conformance question.
#
# Besides the depth, they follow Expat's two counters, each set against the document's own size:
# the bytes read — the document's, and each replacement text read to include an entity, a
# parameter entity included — and the bytes the rewritten document reaches, the default values
# it receives included. Either may pass its allowance only while it stays within
# `_MAX_AMPLIFICATION` times the document, so that a large document is read whatever its size,
# while a small one that amplifies is refused early. The first bounds the time and the second
# the memory: a bomb whose leaf entity is empty writes nothing, and a default value supplied to
# many elements is read once. The counts are 64-bit and the ratio is taken by a division, as
# libxml2 takes it, so that no size overflows, not even with a 32-bit `Int`.
const _MAX_ENTITY_DEPTH = 40
const _READ_ALLOWANCE = 8 * 1024 * 1024          # bytes read that any document may reach
const _WRITE_ALLOWANCE = 64 * 1024 * 1024        # bytes of rewritten document, likewise
const _MAX_AMPLIFICATION = 100

# Charges the reading of a replacement text of `n` bytes to the document's budget.
function _charge!(b::_Budget, n::Int)
    b.read += n
    total = b.doc + b.read
    total >= _READ_ALLOWANCE && total ÷ _MAX_AMPLIFICATION > b.doc && _read_exceeded()
    nothing
end
_charge!(e::InternalEntities, n::Int) = _charge!(e.budget, n)
_charge!(::Nothing, ::Int) = nothing            # no entity declared: `_replacement` finds none

# Checks the rewritten document, `n` bytes long so far.
_check_written(b::_Budget, n::Int) =
    (n >= _WRITE_ALLOWANCE && n ÷ _MAX_AMPLIFICATION > b.doc && _write_exceeded(); nothing)
_check_written(e::InternalEntities, n::Int) = _check_written(e.budget, n)
_check_written(::Nothing, ::Int) = nothing

@noinline _read_exceeded() = error("entity expansion exceeded its bound: the document and the ",
    "replacement texts it includes reach more than 8 MiB, and more than ", _MAX_AMPLIFICATION,
    " times the document's size")
@noinline _write_exceeded() = error("the declarations of the DOCTYPE make the document larger ",
    "than 64 MiB, and more than ", _MAX_AMPLIFICATION, " times its own size")

# A reference to a declared general entity is replaced by its replacement text, and that text's
# own references with it (§4.4.2). Everything else is copied through untouched — a character
# reference, one of the five predefined entities, an undeclared name: the parser reads those
# afterwards, from the document this pass writes. One character is not: the `]` that ends a
# piece at the boundary of an entity (`_write_before_boundary!`). §4.5 bypasses references
# when the declaration is read, so bypassing them again here is what makes `&amp;` in a
# replacement text arrive at the parser as `&amp;` and reach the application as `&`.
#
# Unlike the line-end rewrite, whose output is bounded by its source, an expansion's length is
# not known until it ends — amplification is the point of the bounds above. A growable buffer is
# therefore the right shape here, where a sized one was right there.
#
# A name is read as the tokenizer reads names (`XMLTokenizer.NAME_BYTE_TABLE`): ASCII name
# characters, and every byte of a non-ASCII character (§2.3). `#` passes too, so a character
# reference reads as a name that no declaration binds, and is copied through.
@inline _is_name_byte(b::UInt8) = XMLTokenizer.is_name_byte(b) || b == UInt8('#')

# §4.4.5 Included in Literal: when the reference stands in an attribute value, the quotation
# marks of the replacement text "are not recognized as delimiters". A pass that writes into the
# document has to say so: a quote is written back as a character reference, which the parser
# decodes to the quote it stood for. `<` is left alone on purpose — it is illegal in an attribute
# value (§3.1), and leaving it lets the parser report that rather than this pass hiding it.
@inline function _write_literal(io::IOBuffer, c::AbstractChar, literal::Bool)
    if literal && (c == '"' || c == '\'')
        Base.write(io, c == '"' ? "&#34;" : "&#39;")
    else
        Base.write(io, c)
    end
end

# The document's own text, copied into the rewrite with its line ends normalized (§2.11):
# each CR LF pair and each lone CR is written as one LF. No span ends on the CR of a pair:
# a walk cuts before a quote, a `>`, a `/`, an `&` or the `]` that ends a piece at a
# boundary, or where a text starts, just after a `>`.
function _write_doc!(io::IOBuffer, s::AbstractString)
    n = ncodeunits(s)
    i = 1
    while i <= n
        j = _findbyte(s, UInt8('\r'), i)
        if j === nothing
            Base.write(io, SubString(s, i))
            return nothing
        end
        j > i && Base.write(io, SubString(s, i, prevind(s, j)))
        Base.write(io, UInt8('\n'))
        i = j + 1
        i <= n && codeunit(s, i) == UInt8('\n') && (i += 1)
    end
    return nothing
end

# A span that a walk copies. The document's own text is written with its line ends
# normalized. `asis` says that the span is written as it stands: an entity's text, whose
# literal line ends were normalized when the internal subset was read, and which keeps the
# CRs that its character references give; or the text of a document that holds no CR.
@inline _copy_span!(io::IOBuffer, s::AbstractString, asis::Bool) =
    asis ? (Base.write(io, s); nothing) : _write_doc!(io, s)

# §3.3.3 reads each white space character of an attribute value as one space. The readers do
# that for the value as written, with the CR LF pair already one line end (§2.11), so the
# document's own text is written with its line ends normalized; a character that comes from
# an entity's text is written here as the space it reads as, so that a CR LF pair there
# gives two spaces (W3C valid-sa-110). `entity` says the span is an entity's text, and
# `asis` that a span outside a literal is copied as it stands (`_copy_span!`).
function _write_span!(io::IOBuffer, s::AbstractString, literal::Bool, entity::Bool = false,
                      asis::Bool = entity)
    literal || return _copy_span!(io, s, asis)
    cr = false                                       # the last character was a CR
    for c in s
        if entity
            _write_literal(io, (c == '\t' || c == '\n' || c == '\r') ? ' ' : c, true)
        elseif c == '\n' && cr                       # the LF of a pair, written with its CR
            cr = false
        else
            cr = c == '\r'
            _write_literal(io, cr ? '\n' : c, true)
        end
    end
end

# In content, the readers read one text where the text of an entity meets what stands around
# it, and `:strict` refuses `]]>` in a text ([14] CharData, XML 1.0 §2.4). No production and
# no well-formedness constraint bars a `]]>` that only forms across such a boundary: the
# document and the replacement text of each internal entity are matched apart (§2.1,
# §4.3.2), and W3C's valid rmt-e2e-24 writes `]]&gt;` with `gt` declared. So a piece that
# ends at a boundary with a `]` has that `]` written as `&#93;`. The readers that decode a
# text give the same character, and what keeps the text as it is written shows `&#93;`.
# `s` is such a piece.
function _write_before_boundary!(io::IOBuffer, s::AbstractString, asis::Bool)
    n = ncodeunits(s)
    if n > 0 && codeunit(s, n) == UInt8(']')
        _copy_span!(io, SubString(s, firstindex(s), prevind(s, n)), asis)
        Base.write(io, "&#93;")
    else
        _copy_span!(io, s, asis)
    end
    return nothing
end

# `depth` is the nesting level of `s`: 1 for the document's own text, one more for each entity
# its text comes through. In content, given the declarations `d`, a replacement text that
# carries a `<` is read as markup by `_rewrite_walk!` (§4.4.2), so that the tags it brings are
# rewritten as written ones are; any other is included as text. `boundary` says that, in
# content, the end of `s` is the end of an entity's text: it is for a replacement text
# included whole, and for the last text of one that carries markup.
function _expand_refs!(io::IOBuffer, s::AbstractString, ents::InternalEntities, depth::Int,
                       literal::Bool = false, d::Union{Nothing, _Declarations} = nothing,
                       boundary::Bool = depth > 1)
    depth > _MAX_ENTITY_DEPTH &&
        error("entity expansion exceeded $(_MAX_ENTITY_DEPTH) levels of nesting")
    i = firstindex(s)
    stop = lastindex(s)
    entity = depth > 1
    asis = entity || (d !== nothing && !d.cr)
    while i <= stop
        amp = _findchar(s, UInt8('&'), i)
        if amp === nothing
            piece = SubString(s, i)
            # in content, the end of an entity's text is a boundary
            boundary && !literal ? _write_before_boundary!(io, piece, asis) :
                                 _write_span!(io, piece, literal, entity, asis)
            break
        end
        j = nextind(s, amp)
        while j <= stop && _is_name_byte(codeunit(s, j))
            j = nextind(s, j)
        end
        isref = !(j > stop || codeunit(s, j) != UInt8(';') || j == nextind(s, amp))
        rep = isref ? get(ents.values, SubString(s, nextind(s, amp), prevind(s, j)), nothing) :
                      nothing
        if amp > i
            before = SubString(s, i, prevind(s, amp))
            # in content, what stands before an included entity ends at a boundary
            rep !== nothing && !literal ? _write_before_boundary!(io, before, asis) :
                                          _write_span!(io, before, literal, entity, asis)
        end
        if !isref
            Base.write(io, '&')                      # not a reference: a literal ampersand
            i = nextind(s, amp)
            continue
        end
        if rep === nothing
            Base.write(io, SubString(s, amp, j))
        else
            _charge!(ents, ncodeunits(rep))
            if !literal && d !== nothing && occursin('<', rep)
                _rewrite_walk!(io, rep, d, depth + 1,
                               SubString(s, nextind(s, amp), prevind(s, j)))
            else
                _expand_refs!(io, rep, ents, depth + 1, literal, d)
            end
            _check_written(ents, io.size)
        end
        i = nextind(s, j)
    end
    io
end

#-----------------------------------------------------------------------------# reduction (§3.3.3)
# A value of a type other than CDATA is reported with its spaces reduced: none at either end, one
# for each run. Only #x20 counts. Each white space character reads as one, whether the value
# writes it or an entity's text does, and so does a reference to #x20; `&#9;` and `&#10;` stand
# for characters that are kept (W3C valid-sa-058, 096, 111). The rewrite writes the reduced
# value back in a form the readers report unchanged: a space as a space, any other reference as
# it stands, for them to decode.

# The `;` of the character reference at `i`, where `cu[i]` is `&`, when it stands for #x20, or
# 0. It is read by the readers' own lexer, so a reference counts as a space exactly where they
# would decode one.
@inline function _space_ref_end(cu, i::Int, n::Int)
    (i + 1 <= n && cu[i + 1] == UInt8('#')) || return 0
    j, cp = _charref_at(cu, i, n)
    cp == 0x00000020 ? j : 0
end

@inline _replacement(::Nothing, name::AbstractString) = nothing
@inline _replacement(e::InternalEntities, name::AbstractString) = get(e.values, name, nothing)

# Whether the reduction changes a value's bytes: white space other than single spaces within it,
# a reference to #x20, or a reference to a declared entity. Answered without writing, so that a
# document whose values are already reduced is walked without a copy.
function _changes_when_reduced(s::AbstractString, ents::Union{Nothing, InternalEntities})
    cu = codeunits(s)
    n = length(cu)
    space = true                                     # a space here would be a leading one
    for i in 1:n
        b = cu[i]
        if b == UInt8(' ')
            space && return true                     # leading, or the second of a run
            space = true
        elseif b == UInt8('\t') || b == UInt8('\n') || b == UInt8('\r')
            return true
        else
            space = false
            if b == UInt8('&')
                _space_ref_end(cu, i, n) > 0 && return true
                j = _name_end(cu, i + 1, n)
                j > 0 && _replacement(ents, SubString(s, i + 1, prevind(s, j))) !== nothing &&
                    return true
            end
        end
    end
    space && n > 0                                   # a trailing space
end

# Writes `s` reduced. A reference to a declared entity is replaced by its text, reduced the same
# way and with the value around it: a space that ends the text and one that follows it make one
# run. Any other byte is written as it stands, a reference included, for the readers to decode;
# a quote that would close the value (`q`) is written as a character reference (§4.4.5).
# Returns whether something has been written, and whether a space waits for what follows.
function _write_reduced!(io::IOBuffer, s::AbstractString, ents::Union{Nothing, InternalEntities},
                         q::UInt8, depth::Int, started::Bool = false, pending::Bool = false)
    depth > _MAX_ENTITY_DEPTH &&
        error("entity expansion exceeded $(_MAX_ENTITY_DEPTH) levels of nesting")
    cu = codeunits(s)
    n = length(cu)
    i = 1
    while i <= n
        b = cu[i]
        if b == UInt8(' ') || b == UInt8('\t') || b == UInt8('\n') || b == UInt8('\r')
            pending = started                        # written only if something follows
            i += 1
            continue
        elseif b == UInt8('&')
            j = _space_ref_end(cu, i, n)
            if j > 0
                pending = started
                i = j + 1
                continue
            end
            j = _name_end(cu, i + 1, n)
            rep = j > 0 ? _replacement(ents, SubString(s, i + 1, prevind(s, j))) : nothing
            if rep !== nothing
                _charge!(ents, ncodeunits(rep))
                started, pending =
                    _write_reduced!(io, rep, ents, q, depth + 1, started, pending)
                _check_written(ents, io.size)
                i = j + 1
                continue
            end
        end
        pending && Base.write(io, UInt8(' '))
        pending = false
        started = true
        b == q ? Base.write(io, q == UInt8('"') ? "&#34;" : "&#39;") : Base.write(io, b)
        i += 1
    end
    started, pending
end

# Whether a span holds a reference to a name the subset declares — the test that decides whether
# it is rewritten at all, so that a document declaring entities it never uses is copied verbatim.
function _references_declared(s::AbstractString, ents::InternalEntities)
    i = firstindex(s)
    stop = lastindex(s)
    while (amp = _findchar(s, UInt8('&'), i)) !== nothing
        j = nextind(s, amp)
        while j <= stop && _is_name_byte(codeunit(s, j))
            j = nextind(s, j)
        end
        j <= stop && codeunit(s, j) == UInt8(';') &&
            haskey(ents.values, SubString(s, nextind(s, amp), prevind(s, j))) && return true
        i = nextind(s, amp)
    end
    false
end

"""
    _apply_declarations(src) -> src, or a rewritten copy of the same type

The entry rewrite the four readers share: the document is rewritten once, before any reader
reads it, so that what the internal subset declares applies the same way in all four. A
start tag receives each attribute it leaves out that an ATTLIST gives a default value
(XML 1.0 §3.3.2), after the ones it writes, and the value of an attribute declared with a
type other than CDATA is written reduced (§3.3.3). §4.4.2 includes a general entity's
replacement text "as though it were part of the document at the location the reference was
recognized" — so a reference whose replacement text carries markup produces STRUCTURE, not a
text node holding `<`: the parser reads the rewritten document and builds the nodes itself.

Only content, start tags and attribute values are rewritten. A reference inside a comment, a
CDATA section, a processing instruction or the internal subset is not a reference (§4.4
recognises them in content and in attribute values), so those spans are copied as they
stand, with only their line ends normalized (see below). Nor is a text outside the root
element content: a reference written there is left as it stands, which `Node` and `FlatNode`
refuse from `:structural` on. The pseudo-attributes of the XML declaration are read as
attribute values: a reference written there is still included, although their rules allow
none.

A document that declares nothing costs one probe of its prolog and is returned as it stands, and
so is one whose walk changes nothing. A rewritten document comes back as the type the reader
was given (`_rebuild_source`); a source of a type that cannot be rebuilt is refused with an
`ArgumentError`, only when its document needs the rewrite.

The rewrite has its line ends normalized. §2.11 normalizes them "on input, before parsing",
the internal subset included, and §4.5 resolves the character references of an entity's
text when it is declared. The internal subset is read with its line ends normalized, and
each span of the document that the walk copies is written with them normalized
(`_write_doc!`), while the text of an entity keeps the CRs that its references give. The
rewrite thus holds a CR only where a reference wrote one, and the document is copied once.
A document that holds no CR is searched for one once, and its spans are copied as they
stand.

With `refuse`, which the readers set for `doctype = :refuse`, nothing is applied: a document
that has a DOCTYPE is refused (see `_declared_source`).
"""
_apply_declarations(s::AbstractString, refuse::Bool = false) = first(_declared_source(s, refuse))

"""
    _declared_source(src, refuse = false) -> (source, rewritten::Bool)

What `_apply_declarations` returns, and whether it is the rewritten copy. A reader that
normalizes line ends value by value, as `LazyNode` and `Cursor` do, must not normalize the
values of that copy: its line ends are already normalized, and a CR left in it comes from a
character reference, which stays.

With `refuse`, a document that has a DOCTYPE is refused before any of its declarations is
read, whatever they are, and any other document is returned as it stands. The DOCTYPE is the
one whose declarations would apply, which the tokenizer finds before the root element
(`_doctype_body`). The byte probe is not asked: it only spares the other path a walk of the
prolog, and a refusal must not depend on what it recognises.
"""
function _declared_source(s::AbstractString, refuse::Bool = false)
    if refuse
        _doctype_body(s) === nothing || _doctype_refused()
        return (s, false)
    end
    d = _declarations(s)
    d === nothing && return (s, false)
    bytes = _rewritten_bytes(s, d)
    bytes === nothing && return (s, false)
    rebuilt = _rebuild_source(s, bytes)
    rebuilt === nothing && _unrebuildable(s)
    return (rebuilt, true)
end

@noinline _doctype_refused() =
    error("the document has a DOCTYPE, which doctype = :refuse does not accept")

@noinline _unrebuildable(s::AbstractString) = throw(ArgumentError(
    "XML.jl cannot apply this document's DTD declarations to a source held as $(typeof(s)); " *
    "pass it as a String, or as a StringView over a Vector{UInt8}"))

"""
    _rebuild_source(src, bytes) -> a source of `src`'s own type, or `nothing`

The rewrite produces bytes; this returns them as the type the reader was given, so a reader's
type parameter is the same whether or not the document declared anything. Each method returns
one concrete type, and the fallback returns `nothing`, which `_apply_declarations` turns into an
`ArgumentError`: either way its result is the argument's own type, for every source type.

From Julia 1.14, Base defines `StringView`, and the methods for it follow. Where the type comes
from StringViews.jl instead, the extension that package triggers supplies the same methods; it is
loaded whenever such a `StringView` can exist at all.
"""
_rebuild_source(::AbstractString, ::Vector{UInt8}) = nothing
_rebuild_source(::String, bytes::Vector{UInt8}) = String(bytes)
_rebuild_source(::SubString{String}, bytes::Vector{UInt8}) = SubString(String(bytes))
if isdefined(Base, :StringView)
    # As in the StringViews extension, which gives the reasons for the four types.
    const _ByteView = SubArray{UInt8, 1, Vector{UInt8}, Tuple{UnitRange{Int}}, true}
    _rebuild_source(::Base.StringView{Vector{UInt8}}, bytes::Vector{UInt8}) = Base.StringView(bytes)
    _rebuild_source(::SubString{Base.StringView{Vector{UInt8}}}, bytes::Vector{UInt8}) =
        SubString(Base.StringView(bytes))
    _rebuild_source(::Base.StringView{_ByteView}, bytes::Vector{UInt8}) =
        Base.StringView(view(bytes, 1:length(bytes)))
    _rebuild_source(::SubString{Base.StringView{_ByteView}}, bytes::Vector{UInt8}) =
        SubString(Base.StringView(view(bytes, 1:length(bytes))))
end

# One walk of the document: spans that need no work are copied, references to declared names are
# expanded, the value of an attribute declared with a type other than CDATA is written reduced
# (§3.3.3), and a start tag of a declared element receives, just before its `>` or `/>`, each
# attribute it leaves out that a default supplies (§3.3.2), after the ones it writes. Returns
# `nothing` when nothing was rewritten, so the caller returns its own argument instead of an equal
# copy; the output buffer is created at the first change, so a walk that changes nothing
# allocates none. A DTD that declares no general entity leaves nothing in content to rewrite:
# the walk over start tags alone then does the same work in less time.
function _rewritten_bytes(s::AbstractString, d::_Declarations)
    if d.entities === nothing
        done, bytes = _rewrite_tags(s, d.attributes, d.budget, d.cr)
        done && return bytes
    end
    out = _rewrite_walk!(nothing, s, d, 1)
    out === nothing ? nothing : take!(out)
end

# The output buffer of the walks, for a source of `n` bytes: an eighth more, so that entity
# texts a little longer than their references, or a few default values, fit without regrowing
# it. A regrown buffer costs a second one, and from Julia 1.11 the rewritten document keeps the
# larger one, since `take!` and `String` take its memory as it is.
_rewrite_buffer(n::Int) = IOBuffer(sizehint = n + n >> 3 + 64)

# The walk over start tags, for a DTD that declares attributes and no general entity. The bytes
# between two tags are stepped over by a search for `<`; a comment, a CDATA section and a
# processing instruction to their ends; the start tag of an element the table does not name to
# its `>`, past its quoted values. A start tag of a named element has its values reduced and its
# defaults supplied as `_rewrite_walk!` does. The DOCTYPE is read by the tokenizer. On any
# form this walk does not expect it returns `(false, nothing)`, and `_rewrite_walk!` reads
# the document instead; otherwise `(true, bytes)`, `bytes` being `nothing` when nothing was
# rewritten. Every search for a byte goes through `_findbyte_cu`. `cr` says whether the
# document holds a CR, as in `_Declarations`.
function _rewrite_tags(s::AbstractString, attrs::Dict{String, Vector{_DeclaredAttr}},
                       budget::_Budget = _Budget(ncodeunits(s)), cr::Bool = true)
    cu = codeunits(s)
    n = length(cu)
    out = nothing
    pos = 1
    written = Bool[]
    i = _findbyte_cu(s, cu, UInt8('<'), _after_doctype(s))
    while i !== nothing && i < n
        b = cu[i + 1]
        if b == UInt8('/')                                   # an end tag: nothing in it counts
            i = _findbyte_cu(s, cu, UInt8('<'), i + 2)
            continue
        elseif b == UInt8('?')                               # a processing instruction
            j = _find_bytes(s, cu, (UInt8('?'), UInt8('>')), i + 2)
            j == 0 && return (false, nothing)
            i = _findbyte_cu(s, cu, UInt8('<'), j + 2)
            continue
        elseif b == UInt8('!')
            if i + 3 <= n && _spells(cu, i + 2, (UInt8('-'), UInt8('-')))
                j = _find_bytes(s, cu, (UInt8('-'), UInt8('-'), UInt8('>')), i + 4)
            elseif i + 8 <= n && _spells(cu, i + 2, _CDATA_OPENING)
                j = _find_bytes(s, cu, (UInt8(']'), UInt8(']'), UInt8('>')), i + 9)
            else
                return (false, nothing)
            end
            j == 0 && return (false, nothing)
            i = _findbyte_cu(s, cu, UInt8('<'), j + 3)
            continue
        end
        _is_name_start_byte(b) || return (false, nothing)
        j = i + 1                                            # a start tag: its name
        while j <= n && XMLTokenizer.is_name_byte(cu[j])
            j += 1
        end
        current = get(attrs, SubString(s, i + 1, prevind(s, j)), nothing)
        if current !== nothing
            resize!(written, length(current))
            fill!(written, false)
        end
        k = j                                                # then its attributes, to its end
        while true
            while k <= n && XMLTokenizer.is_whitespace(cu[k])
                k += 1
            end
            k > n && return (false, nothing)
            c = cu[k]
            if c == UInt8('>') || (c == UInt8('/') && k < n && cu[k + 1] == UInt8('>'))
                if current !== nothing
                    for a in eachindex(current)
                        att = current[a]
                        (written[a] || att.supplied === nothing) && continue
                        out === nothing && (out = _rewrite_buffer(n))
                        _copy_span!(out, SubString(s, pos, prevind(s, k)), !cr)
                        Base.write(out, ' ', att.name, "=\"", att.supplied, '"')
                        _check_written(budget, out.size)
                        pos = k
                    end
                end
                k += c == UInt8('>') ? 1 : 2
                break
            end
            XMLTokenizer.is_name_byte(c) || return (false, nothing)
            a0 = k
            while k <= n && XMLTokenizer.is_name_byte(cu[k])
                k += 1
            end
            a1 = k
            while k <= n && XMLTokenizer.is_whitespace(cu[k])
                k += 1
            end
            (k <= n && cu[k] == UInt8('=')) || return (false, nothing)
            k += 1
            while k <= n && XMLTokenizer.is_whitespace(cu[k])
                k += 1
            end
            (k <= n && (cu[k] == UInt8('"') || cu[k] == UInt8('\''))) || return (false, nothing)
            q = cu[k]
            v0 = k
            v1 = _findbyte_cu(s, cu, q, k + 1)
            v1 === nothing && return (false, nothing)
            k = v1 + 1
            current === nothing && continue
            name = SubString(s, a0, prevind(s, a1))
            reduce_value = false
            for a in eachindex(current)
                current[a].name == name || continue
                written[a] = true
                reduce_value = current[a].normalize
            end
            reduce_value || continue
            inner = SubString(s, v0 + 1, prevind(s, v1))
            _changes_when_reduced(inner, nothing) || continue
            out === nothing && (out = _rewrite_buffer(n))
            _copy_span!(out, SubString(s, pos, v0), !cr)
            _write_reduced!(out, inner, nothing, q, 1)
            pos = v1
        end
        i = _findbyte_cu(s, cu, UInt8('<'), k)
    end
    out === nothing && return (true, nothing)
    pos <= n && _copy_span!(out, SubString(s, pos), !cr)
    (true, take!(out))
end

# The position after the DOCTYPE, which the tokenizer reads over the prolog; 1 when the root
# element comes first.
function _after_doctype(s::AbstractString)
    for tok in XMLTokenizer.tokenize(s, 1)
        tok.kind === XMLTokenizer.TokenKinds.DOCTYPE_CLOSE &&
            return XMLTokenizer._data_stop(tok, s) + 1
        tok.kind === XMLTokenizer.TokenKinds.OPEN_TAG && return 1
    end
    1
end

const _CDATA_OPENING = Tuple(codeunits("[CDATA["))   # after the `<!`

# The first index at or after `i` where the bytes `seq` start in `cu`, the code units of
# `s`, or 0 if they start nowhere.
function _find_bytes(s::AbstractString, cu, seq::NTuple{N, UInt8}, i::Int) where {N}
    n = length(cu)
    while true
        j = _findbyte_cu(s, cu, seq[1], i)
        (j === nothing || j + N - 1 > n) && return 0
        _spells(cu, j, seq) && return j
        i = j + 1
    end
end

# The walk itself, over the document (`depth` 1) or over the replacement text of an entity
# included in content that carries markup (`depth` > 1), which it reads the same way: the tags
# that text brings receive their defaults and reduction, and a reference in one of their values
# is included in literal. Every character of such a value is an entity's, so its white space
# reads as spaces even where it names no entity. The text must be balanced content (§4.3.2).
function _rewrite_walk!(out::Union{Nothing, IOBuffer}, s::AbstractString, d::_Declarations,
                        depth::Int, entity::AbstractString = "")
    fragment = depth > 1
    asis = fragment || !d.cr                         # see `_copy_span!`
    if fragment
        depth > _MAX_ENTITY_DEPTH &&
            error("entity expansion exceeded $(_MAX_ENTITY_DEPTH) levels of nesting")
        _is_balanced(s) || _unbalanced(entity)
    end
    ents = d.entities
    attrs = d.attributes
    # Token offsets are root-relative, so a source that is itself a view over a larger string
    # reports positions past its own start; subtracting its offset returns them to the index
    # space of `s`, which is what the copied spans below are indexed in.
    base = XMLTokenizer._data_offset(s)
    pos = 1                                          # 1-based byte position of the next byte to copy
    current = nothing                                # the declared attributes of the open start tag
    written = Bool[]                                 # which of them the tag writes
    reduce_value = false                             # the next value is of a type other than CDATA
    level = 0                                        # the elements of `s` that are open
    in_decl = false                                  # between `<?xml` and its `?>`
    for tok in XMLTokenizer.tokenize(s, 1)
        k = tok.kind
        if k === XMLTokenizer.TokenKinds.OPEN_TAG
            level += 1
            attrs === nothing && continue
            current = get(attrs, XMLTokenizer.tag_name(tok, s), nothing)
            current === nothing && continue
            resize!(written, length(current))
            fill!(written, false)
            continue
        elseif k === XMLTokenizer.TokenKinds.ATTR_NAME
            reduce_value = false
            current === nothing && continue
            name = XMLTokenizer.raw(tok, s)
            for i in eachindex(current)
                current[i].name == name || continue
                written[i] = true
                reduce_value = current[i].normalize
            end
            continue
        elseif k === XMLTokenizer.TokenKinds.ATTR_VALUE && reduce_value
            reduce_value = false
            span = XMLTokenizer.raw(tok, s)
            inner = SubString(span, nextind(span, firstindex(span)),
                              prevind(span, lastindex(span)))
            _changes_when_reduced(inner, ents) || continue
            start = tok.offset - base + 1
            out === nothing && (out = _rewrite_buffer(ncodeunits(s)))
            _copy_span!(out, SubString(s, pos, prevind(s, start)), asis)
            q = codeunit(span, 1)
            Base.write(out, q)
            _write_reduced!(out, inner, ents, q, depth)
            Base.write(out, q)
            pos = start + tok.ncodeunits
            continue
        elseif k === XMLTokenizer.TokenKinds.TAG_CLOSE || k === XMLTokenizer.TokenKinds.SELF_CLOSE
            k === XMLTokenizer.TokenKinds.SELF_CLOSE && (level -= 1)   # it ends a start tag
            current === nothing && continue
            start = tok.offset - base + 1
            for i in eachindex(current)
                a = current[i]
                (written[i] || a.supplied === nothing) && continue
                out === nothing && (out = _rewrite_buffer(ncodeunits(s)))
                _copy_span!(out, SubString(s, pos, prevind(s, start)), asis)
                Base.write(out, ' ', a.name, "=\"", a.supplied, '"')
                _check_written(d.budget, out.size)
                pos = start
            end
            current = nothing
            continue
        elseif k === XMLTokenizer.TokenKinds.CLOSE_TAG
            # An end tag that closes nothing leaves the count at zero, so that the element
            # after it is not taken to stand outside every element.
            level > 0 && (level -= 1)
            continue
        end
        ents === nothing && continue
        # The `version`, `encoding` and `standalone` of the XML declaration are no attribute
        # values: their rules ([24], [80], [32]) allow no reference, and §4.4 includes one
        # in the content of an element or in an attribute value. They are copied as they
        # stand.
        k === XMLTokenizer.TokenKinds.XML_DECL_OPEN && (in_decl = true)
        k === XMLTokenizer.TokenKinds.XML_DECL_CLOSE && (in_decl = false)
        (k === XMLTokenizer.TokenKinds.TEXT || k === XMLTokenizer.TokenKinds.ATTR_VALUE) || continue
        in_decl && continue
        # A text of the document that stands outside the root element is not content, and a
        # reference written there is not included: §4.4 includes one "anywhere after the
        # start-tag and before the end-tag of an element", or in an attribute value. It is
        # copied as it stands, for the readers that check the document to refuse it.
        k === XMLTokenizer.TokenKinds.TEXT && !fragment && level == 0 && continue
        span = XMLTokenizer.raw(tok, s)
        if !(tok.has_entities && _references_declared(span, ents))
            # nothing to include; in a replacement text a value is still rewritten for its
            # white space
            (fragment && k === XMLTokenizer.TokenKinds.ATTR_VALUE && _attr_ws_dirty(span)) ||
                continue
        end
        start = tok.offset - base + 1
        out === nothing && (out = _rewrite_buffer(ncodeunits(s)))
        _copy_span!(out, SubString(s, pos, prevind(s, start)), asis)
        if tok.kind === XMLTokenizer.TokenKinds.ATTR_VALUE
            # the span carries its delimiters; only what they enclose is expanded, in literal
            q = span[firstindex(span)]
            Base.write(out, q)
            _expand_refs!(out, SubString(span, nextind(span, firstindex(span)), prevind(span, lastindex(span))),
                          ents, depth, true)
            Base.write(out, q)
        else
            # of the texts of a replacement text, only the last one ends at a boundary
            _expand_refs!(out, span, ents, depth, false, d,
                          fragment && start + tok.ncodeunits > ncodeunits(s))
        end
        pos = start + tok.ncodeunits
    end
    out === nothing && return nothing
    if pos <= ncodeunits(s)
        # the end of an entity's text is a boundary (`_write_before_boundary!`)
        fragment ? _write_before_boundary!(out, SubString(s, pos), asis) :
                   _copy_span!(out, SubString(s, pos), asis)
    end
    out
end

# Whether a replacement text is balanced content (§4.3.2): every element it opens is closed
# within it, it closes none it did not open, and it ends outside any tag. A tag cut at its end
# makes the tokenizer raise its `ArgumentError`, which is a no.
function _is_balanced(s::AbstractString)
    level = 0
    start_tag = false                                # inside a start tag
    end_tag = false                                  # inside an end tag
    try
        for tok in XMLTokenizer.tokenize(s, 1)
            k = tok.kind
            if k === XMLTokenizer.TokenKinds.OPEN_TAG
                start_tag = true
            elseif k === XMLTokenizer.TokenKinds.CLOSE_TAG
                level -= 1
                level < 0 && return false
                end_tag = true
            elseif k === XMLTokenizer.TokenKinds.TAG_CLOSE
                start_tag && (level += 1)
                start_tag = end_tag = false
            elseif k === XMLTokenizer.TokenKinds.SELF_CLOSE
                start_tag = false
            end
        end
    catch e
        e isa ArgumentError || rethrow()
        return false
    end
    level == 0 && !start_tag && !end_tag
end

@noinline _unbalanced(name::AbstractString) = error("not well-formed: the replacement text of " *
    "entity \"$name\" is not balanced content (XML 1.0 §4.3.2)")

#-----------------------------------------------------------------------------# :strict (§2.8, §3.1, §4.1)
"""
    _strict_context(xml) -> _StrictContext

What `:strict` checks of the DTD before the parse, and what it passes to the reference
check. The declarations are read, by the reader the inclusion uses, never searched as text.

A parameter-entity reference inside a markup declaration of the internal subset is refused
(§2.8, PEs in Internal Subset). A default value is refused when it holds a `<`, written or
through an entity (§3.1), or names an external or an unparsed entity (§3.1, §4.1), whether a
tag ever receives it or not.

The constraint "Entity Declared" (§4.1) binds only where a missing name is certain: in a
document without DTD, in one whose DTD is an internal subset with no parameter-entity reference
between its declarations, and in a standalone document, whatever its DTD holds. Where it binds,
a default value that names an entity not declared before it is refused as well. An entity
declared external or unparsed is declared: the reference check refuses an unparsed one anywhere
and an external one in an attribute value, and leaves an external one in content as written.
"""
function _strict_context(xml::AbstractString)
    _has_doctype(xml) || return _NO_DTD
    body = _doctype_body(xml)
    body === nothing && return _NO_DTD
    _check_pe_refs_in_markup(body)
    standalone = _declares_standalone(xml)
    rec = _StrictRecord()
    r = _doctype_record(body, standalone, rec, _Budget(ncodeunits(xml)))
    names = standalone || (!_names_external_subset(body) && !rec.pe_refs)
    r === nothing || _check_defaults(rec, r.entities, names, r.budget)
    _StrictContext(names, isempty(rec.external) ? nothing : rec.external,
                   isempty(rec.unparsed) ? nothing : rec.unparsed)
end

# A general entity's rank, and whether it is declared external or unparsed, the first
# declaration binding (§4.2). `s[start:stop - 1]` is the declaration: an external one that
# names a notation after its last literal is unparsed.
function _record_entity!(rec::_StrictRecord, decl, s::String, start::Int, stop::Int)
    haskey(rec.order, decl.name) && return
    rec.order[decl.name] = length(rec.order) + 1
    decl.value === nothing || return
    gt = prevind(s, stop)
    q = findprev(c -> c == '"' || c == '\'', s, gt)
    ndata = q !== nothing && q > start && occursin("NDATA", SubString(s, q, gt))
    push!(ndata ? rec.unparsed : rec.external, decl.name)
end

# Whether the DOCTYPE names an external subset: `SYSTEM` or `PUBLIC` after the root's name.
function _names_external_subset(body::AbstractString)
    s = String(body)
    name, pos = _dtd_name_at(s, _dtd_skip_ws(s, 1))
    name === nothing && return false
    rest = SubString(s, _dtd_skip_ws(s, pos))
    startswith(rest, "SYSTEM") || startswith(rest, "PUBLIC")
end

# WFC: PEs in Internal Subset (§2.8). Between two declarations a parameter-entity reference is
# allowed; inside one it is not: in the literal of an entity, nor anywhere in the body of an
# ELEMENT, ATTLIST or NOTATION outside a literal. A default value, a system or public literal, a
# comment and a processing instruction read `%` as a character.
function _check_pe_refs_in_markup(body::AbstractString)
    s = String(body)
    n = ncodeunits(s)
    pos = _doctype_declarations_start(s)
    while pos <= n
        if s[pos] == ']'
            return
        elseif startswith(SubString(s, pos), "<!--")
            stop = findnext("-->", s, pos + 4)
            stop === nothing && return
            pos = last(stop) + 1
        elseif startswith(SubString(s, pos), "<?")
            stop = findnext("?>", s, pos + 2)
            stop === nothing && return
            pos = last(stop) + 1
        elseif startswith(SubString(s, pos), "<!")
            pos = _check_declaration(s, pos)
        else
            pos = nextind(s, pos)
        end
    end
end

# The position after the `[` that opens the internal subset, read past the literals of the
# DOCTYPE's head; past the end when it has none.
function _doctype_declarations_start(s::String)
    n = ncodeunits(s)
    pos = 1
    while pos <= n
        c = s[pos]
        if c == '"' || c == '\''
            stop = findnext(c, s, nextind(s, pos))
            stop === nothing && return n + 1
            pos = nextind(s, stop)
        elseif c == '['
            return nextind(s, pos)
        else
            pos = nextind(s, pos)
        end
    end
    n + 1
end

# One declaration, from its `<!` to its `>`, checked for a parameter-entity reference. An
# entity's first literal is its value unless SYSTEM or PUBLIC comes before it, as a word after
# the declared name, which may itself be spelled SYSTEM; every other literal is an identifier
# or a default value. Returns the position after the `>`.
function _check_declaration(s::String, pos::Int)
    n = ncodeunits(s)
    entity = startswith(SubString(s, pos), "<!ENTITY")
    identifiers = false
    literals = 0
    words = 0                                        # ENTITY, then the name, then a keyword
    i = pos + 2
    while i <= n
        c = s[i]
        if c == '>'
            return i + 1
        elseif c == '"' || c == '\''
            stop = findnext(c, s, nextind(s, i))
            stop === nothing && return n + 1
            if entity && !identifiers && literals == 0
                k = nextind(s, i)
                while k < stop
                    if s[k] == '%'
                        j = _pe_ref_end(s, k, prevind(s, stop))
                        j > 0 && _pe_in_markup(SubString(s, k, j))
                    end
                    k = nextind(s, k)
                end
            end
            literals += 1
            i = nextind(s, stop)
        elseif c == '%'
            j = _pe_ref_end(s, i, n)
            j > 0 && _pe_in_markup(SubString(s, i, j))
            i = nextind(s, i)
        elseif _dtd_is_name_char(c)
            word, i = _dtd_name_at(s, i)
            words += 1
            words > 2 && (word == "SYSTEM" || word == "PUBLIC") && (identifiers = true)
        else
            i = nextind(s, i)
        end
    end
    n + 1
end

# The `;` that ends a parameter-entity reference opening at `s[i] == '%'`, no later than
# `stop`, or 0: a `%` followed by space is the mark of a parameter-entity declaration.
function _pe_ref_end(s::String, i::Int, stop::Int)
    j = nextind(s, i)
    (j <= stop && _dtd_is_name_char(s[j])) || return 0
    while j <= stop && _dtd_is_name_char(s[j])
        j = nextind(s, j)
    end
    j <= stop && s[j] == ';' ? j : 0
end

@noinline _pe_in_markup(ref::AbstractString) = error("not well-formed: parameter-entity ",
    "reference \"", ref, "\" inside a markup declaration of the internal subset (XML 1.0 §2.8)")

# The constraints on each default value (§3.1, §4.1), checked with the declarations, whether
# a tag receives the value or not. `rank` counts the general entities declared before the
# ATTLIST, among which an entity the value names must be where "Entity Declared" binds. An
# entity's text is checked through, as an attribute value that names it would include it, and
# read within the same bounds as an inclusion: the value of a declaration that does not bind is
# checked too, and no inclusion has read its entities before.
function _check_defaults(rec::_StrictRecord, values::Dict{String, String}, names::Bool,
                         budget::_Budget)
    for (element, attribute, literal, rank) in rec.defaults
        occursin('<', literal) && _bad_default(element, attribute, "holds a `<`", "§3.1")
        _check_default_refs(literal, rec, values, names, rank, element, attribute, 1, budget)
    end
end

function _check_default_refs(text::AbstractString, rec::_StrictRecord, values::Dict{String, String},
                             names::Bool, rank::Int, element::String, attribute::String, depth::Int,
                             budget::_Budget)
    depth > _MAX_ENTITY_DEPTH && return              # a cycle is refused before the parse
    cu = codeunits(text)
    n = length(cu)
    i = findnext(==(UInt8('&')), cu, 1)
    while i !== nothing
        next = i + 1
        if i + 1 <= n && cu[i + 1] == UInt8('#')
            j, _ = _charref_at(cu, i, n)
            j > 0 && (next = j + 1)
        elseif (j = _name_end(cu, i + 1, n)) > 0
            next = j + 1
            _, len = _predefined_at(cu, i, n)
            if len == 0
                name = SubString(text, i + 1, prevind(text, j))
                ref = String(cu[i:j])
                name in rec.unparsed &&
                    _bad_default(element, attribute, "names unparsed entity \"$ref\"", "§4.1")
                name in rec.external &&
                    _bad_default(element, attribute, "names external entity \"$ref\"", "§3.1")
                r = get(rec.order, name, 0)
                if names && r == 0
                    _bad_default(element, attribute, "names undeclared entity \"$ref\"", "§4.1")
                elseif names && depth == 1 && r > rank
                    _bad_default(element, attribute, "names entity \"$ref\", declared after it",
                                 "§4.1")
                end
                rep = get(values, name, nothing)
                if rep !== nothing
                    occursin('<', rep) &&
                        _bad_default(element, attribute, "holds a `<` through entity \"$ref\"",
                                     "§3.1")
                    _charge!(budget, ncodeunits(rep))
                    _check_default_refs(rep, rec, values, names, rank, element, attribute,
                                        depth + 1, budget)
                end
            end
        end
        i = findnext(==(UInt8('&')), cu, next)
    end
end

@noinline _malformed_attlist(decl::AbstractString) = error("not well-formed: malformed ATTLIST ",
    "declaration ", repr(first(decl, 60)), length(decl) > 60 ? "…" : "", " (XML 1.0 §3.3)")

@noinline _bad_default(element, attribute, what, section) = error("not well-formed: the default ",
    "value of attribute \"", attribute, "\" of \"", element, "\" ", what, " (XML 1.0 ", section,
    ")")
