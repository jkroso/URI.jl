@use "github.com/jkroso/Prospects.jl" @struct Field
@use "./FSPath.jl" FSPath AbsolutePath on_drive

const regex = r"
  (?:(?<protocol>[^:/?#]+):)?
  (?://)?(?:(?<username>[^/>#@:]+)(?::(?<password>[^/>#@]+))?@)?
  (?<host>[^:/?#\[]*)?
  (?::(?<port>\d{1,5}))?
  (?<path>[^?\#]*)?
  (?:\?(?<query>[^\#]*))?
  (?:\#(?<fragment>.+))?
"x

const empty_query = NamedTuple{(),Tuple{}}([])

@struct struct URI{protocol}
  username::AbstractString=""
  password::AbstractString=""
  host::AbstractString=""
  port::UInt16=UInt16(0)
  path::FSPath=FSPath("")
  query::NamedTuple=empty_query
  fragment::AbstractString=""
end

const empty_uri = URI{Symbol("")}()

"The text of the path that the address of a file has. On Windows an address has a `/` before the letter of the drive, as in `file:///C:/a.md`, and the path hasn't."
file_path(protocol, path) = Sys.iswindows() && Symbol(protocol) == :file ? replace(path, r"^/(?=[a-zA-Z]:)" => "") : path

"Parse a URI from a String"
URI(uri::AbstractString; defaults=empty_uri) = begin
  m = match(regex, uri)
  @assert !isnothing(m) "Invalid URI: '$uri'"
  protocol,user,pass,host,port,path,query,frag = m.captures
  protocol = Symbol(isnothing(protocol) ? defaults.protocol : protocol)
  URI{protocol}(
    isnothing(user) ? defaults.username : decode(user),
    isnothing(pass) ? defaults.password : decode(pass),
    isempty(host) ? defaults.host : host,
    isnothing(port) ? defaults.port : parse(UInt16, port),
    isempty(path) ? defaults.path : convert(FSPath, file_path(protocol, decode(path))),
    isnothing(query) ? defaults.query : decode_query(m[7]),
    isnothing(frag) ? defaults.fragment : frag)
end

# The parts of a URI reference, as RFC 3986 reads them (appendix B). A part that's not
# written is `nothing`, which isn't the same as one that's written empty, like the `?` of `a?`.
const reference = r"^(?:(?<scheme>[A-Za-z][A-Za-z0-9+.-]*):)?(?://(?<authority>[^/?#]*))?(?<path>[^?#]*)(?:\?(?<query>[^#]*))?(?:#(?<fragment>.*))?$"s

"""
The URI that `ref` names when it's written in the document at `base`, as a
link in a web page is read (RFC 3986, section 5). A relative URI means
something only where it's written: in the page at `http://a.com/b/c.html`,
`d.html` is `http://a.com/b/d.html` and `#e` is `http://a.com/b/c.html#e`.

Here a `ref` with no `//` names no host, so `notes.md` is a file beside
`base`. `URI("notes.md")` has no `base`, and takes `notes.md` for the name of
a host, as an address bar does.

```julia
URI("d.html", uri"http://a.com/b/c.html") == uri"http://a.com/b/d.html"
URI("../d.md#L12", uri"file:///a/b/c.md") == uri"file:///a/d.md#L12"
```
"""
URI(ref::AbstractString, base::URI{protocol}) where protocol = begin
  m = match(reference, ref)
  m === nothing && return URI(ref)
  # A URI with a scheme, like https:, means the same wherever it's written
  isnothing(m[:scheme]) || return URI(ref)
  # One that starts with // has a host of its own, and takes the scheme of the document
  if !isnothing(m[:authority])
    u = URI(ref)
    return URI{protocol}(u.username, u.password, u.host, u.port, u.path, u.query, u.fragment)
  end
  path = decode(m[:path])
  query = isnothing(m[:query]) ? (isempty(path) ? base.query : empty_query) : decode_query(m[:query])
  URI{protocol}(base.username, base.password, base.host, base.port, joined(base, path), query, something(m[:fragment], ""))
end

"The path of `base` with `path` read from the folder of its last part, as RFC 3986 merges them. A `path` that starts with `/` is whole as it is."
joined(base::URI, path::AbstractString) = begin
  isempty(path) && return base.path
  if startswith(path, '/')
    on_drive(base.path) || return FSPath(path)
    # It's whole but for its drive, which is the one that `base` is on
    path = file_path(:file, path)
    return FSPath(startswith(path, '/') ? base.path[1] * path : path)
  end
  # The folder of a path with one part, like /a.md, is its root. A host with no path is at its root too.
  root = base.path isa AbsolutePath || !isempty(base.host)
  folder = length(base.path) > 1 ? base.path[begin:end-1] : FSPath(root ? "/" : "")
  folder * path
end

Base.getproperty(u::URI{x}, ::Field{:protocol}) where x = x

function Base.show(io::IO, u::URI)
  write(io, "uri\"")
  print(io, u)
  write(io, '"')
end

const non_hierarchical = Set{Symbol}(Symbol.(split("gopher hdl mailto tel news wais snews sip sips")))

function Base.print(io::IO, u::URI{protocol}) where protocol
  if protocol != Symbol("")
    write(io, protocol, ':')
    isempty(u.username) && isempty(u.host) || protocol in non_hierarchical || write(io,  "//")
  end
  if !isempty(u.username)
    write(io, encode_component(u.username))
    isempty(u.password) || write(io, ':', encode_component(u.password))
    write(io, '@')
  end
  write(io, u.host)
  u.port == 0 || write(io, ':', string(u.port))
  if on_drive(u.path)
    # The address of a file on a drive has a `/` before the drive's letter
    write(io, '/', replace(u.path[1], '\\' => '/'), '/')
    join(io, (encode_component(part) for part in collect(u.path)[2:end]), '/')
  elseif !isempty(u.path)
    print(io, map(encode_component, u.path))
  end
  isempty(u.query) || write(io, '?', encode_query(u.query))
  isempty(u.fragment) || write(io, '#', u.fragment)
end

"""
Enables shorthand syntax `uri"mailto:pretty@julia"`
"""
macro uri_str(str) URI(str) end

"""
Parse a query string
"""
decode_query(str::AbstractString) = begin
  pairs = split(str, '&'; keepempty=false)
  l = length(pairs)
  keys = Vector{Symbol}(undef, l)
  vals = Vector{String}(undef, l)
  for i in 1:l
    parts = split(pairs[i], "=")
    keys[i] = Symbol(decode(parts[1]))
    vals[i] = length(parts) == 2 ? decode(parts[2]) : ""
  end
  NamedTuple{Tuple(keys), NTuple{l,String}}(vals)
end

"""
Replace hex string excape codes to make the uri readable again. Each code is a byte, and a character
outside ASCII is several of them, so codes in a row are read together as UTF-8. If they aren't UTF-8 then
each byte is a character of its own, as it is in Latin-1
"""
decode(str::AbstractString) = replace(str, hex_regex=>decode_match)
decode_match(hex) = begin
  bytes = hex2bytes(replace(hex, '%'=>""))
  isvalid(String, bytes) ? String(bytes) : String(map(Char, bytes))
end
const hex_regex = r"(?:%[0-9a-f]{2})+"i

"""
Serialize an associative datastructure into a query string
"""
encode_query(data) = join((encode_query(p) for p in pairs(data)), '&')
encode_query(p::Pair) = join(filter!(!isempty, map(encode_component, p)), '=')

const component_blacklist = Set("/=?#:@& []{}")
const blacklist = Set("<>\",;+\$![]'* {}|\\^`" * String(map(Char, 0:31)) * Char(127))

"""
Hex encode characters that would otherwise cause problems in some of the contexts that URI's
are used, such as HTTP requests
"""
encode(str::AbstractString) = replace(str, blacklist=>encode_match)
encode_match(substr) = string('%', uppercase(string(UInt32(substr[1]), base=16, pad=2)))

"""
Hex encode characters that are used as structural delimeters in URI's
"""
encode_component(::Nothing) = ""
encode_component(value) = encode_component(string(value))
encode_component(str::AbstractString) = replace(str, component_blacklist=>encode_match)
