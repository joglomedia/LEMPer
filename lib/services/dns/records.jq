# Input is the core compiler's full, single-line-per-RR representation. Keep
# each original line opaque for rendering, except for the selected set and SOA.
def unsupported: null | halt_error(6);
def denied: null | halt_error(3);
def absolute: if . == "@" then $apex else . + "." + $apex end;
def relative: if . == $apex then "@" else rtrimstr("." + $apex) end;
def local_name: . == $apex or endswith("." + $apex);
def owner_label: test("\\A[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?\\z");
def owner: type == "string" and length > 0 and (absolute | length <= 254)
    and (. == "@" or (split(".") | all(.[]; owner_label)));
def target: length <= 254
    and test("\\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}\\.\\z");
def editable_type: IN("A","AAAA","CNAME","MX","TXT");
def lines: rtrimstr("\n") | if . == "" then [] else split("\n") end;
def reservations:
    ($policy | lines) as $names
    | if $policy != "\n" and ($names | length <= 128 and all(.[]; owner)) then
        reduce $names[] as $n ({}; .[$n | absolute] = true)
      else denied end;

def parse_record:
    . as $line
    | (capture("\\A(?<name>[^ \t]+)[ \t]+(?<ttl>[0-9]+)[ \t]+IN[ \t]+(?<type>[A-Z][A-Z0-9-]*)[ \t]+(?<data>[ -~]+)\\z")
       // unsupported)
    | .name |= ascii_downcase | .ttl |= tonumber
    | if (.name | ltrimstr("*.") | local_name and (relative | owner) and . == (relative | absolute))
          and .ttl <= 2147483647
      then . + {$line} else unsupported end;

# A TXT RR can contain multiple character-strings or non-printable bytes.
# Expose one printable character-string only. BIND canonicalizes printable
# quotes and backslashes as \" and \\; JSON decodes precisely those two escapes.
def text_literal:
    if test("\\A\"(?:[^\"\\\\]|\\\\[\"\\\\])*\"\\z") then
        fromjson | if type == "string" and test("\\A[ -~]{0,255}\\z") then . else null end
    else null end;
def mx:
    ascii_downcase
    | (capture("\\A(?<pref>[0-9]{1,5}) (?<host>[^ ]+)\\z") // {})
    | if (.host // "" | target) and (.pref | tonumber <= 65535)
      then "\(.pref | tonumber) \(.host)" else null end;
def value($type):
    if $type == "TXT" then text_literal
    elif $type == "CNAME" then ascii_downcase | if target then . else null end
    elif $type == "MX" then mx
    else . end;

def authority($rrs; $reserved):
    reduce $rrs[] as $r ({cuts:$reserved, hosts:{}, aliases:{}, no_alias:{}, names:{}, wild_aliases:{}};
        .names[$r.name] = true
        | if $r.type == "NS" or $r.type == "SOA" then
            ($r.data | split(" ")[0] | ascii_downcase) as $host
            | if ($host | target) then .hosts[$host] = true else unsupported end
            | if $r.type == "NS" and $r.name != $apex then .cuts[$r.name] = true else . end
        elif $r.type == "DNAME" then .cuts[$r.name] = true
        elif $r.type == "CNAME" then .aliases[$r.name] = ($r.data | ascii_downcase)
            | if $r.name | startswith("*.") then .wild_aliases[$r.name | ltrimstr("*.")] = true else . end
        elif $r.type == "MX" or $r.type == "SRV" then .no_alias[$r.data | split(" ")[-1] | ascii_downcase] = true
        else . end
        # Wildcard redirection/delegation needs a wildcard-aware resolver.
        | if ($r.name | startswith("*.")) and ($r.type | IN("DNAME","NS")) then unsupported else . end);

def within($subtrees):
    (relative | split(".")) as $labels
    | $subtrees[$apex] == true
        or any(range(0; $labels|length); . as $i | $subtrees[$labels[$i:] | join(".") | absolute] == true);
def protected($rules):
    . as $name
    | if (local_name | not) then false
      else startswith("*.") or $rules.hosts[$name] == true or within($rules.cuts)
          or any(relative | split(".")[]; IN("_acme-challenge","_domainkey","_dmarc"))
      end;

def valid_destination($rules; $kind; $origin; $seen):
    . as $host
    | if (target | not) or ($host == $origin and $kind == "CNAME") or protected($rules) then false
      # An absent in-zone destination may synthesize a wildcard CNAME. Never
      # assume it is an address or the terminal node of an alias chain.
      elif local_name and ($rules.names[$host] | not) and within($rules.wild_aliases) then false
      elif $rules.aliases[$host] then
        if $kind == "MX" or ($seen|length) >= 16 or ($seen|index($host)) != null then false
        else $rules.aliases[$host] | valid_destination($rules; $kind; $origin; $seen + [$host]) end
      else true end;

def snapshot($set):
    if ($set | length) == 0 then {ttl:0, values:[]}
    else ($set | map(.data | value($set[0].type))) as $values
        | if any($values[]; . == null) then null else {ttl:$set[0].ttl,values:($values | sort)} end
    end;

def normalize($e; $rules):
    if ($e.owner | owner | not) or ($e.owner | absolute | protected($rules)) then unsupported else $e end
    | . as $e | .values |= map(
        if $e.type == "CNAME" or $e.type == "MX" then
            value($e.type) // unsupported
            | if (split(" ")[-1] | valid_destination($rules; $e.type; ($e.owner | absolute); []))
              then . else unsupported end
        else . end);

lines | (if length > 1024 then unsupported else map(parse_record) end) as $rrs
| ($rrs | map(select(.type == "SOA"))) as $soa
| if ($soa | length) != 1 or $soa[0].name != $apex then unsupported else . end
| ($soa[0].data | split(" ")) as $fields
| if ($fields | length) != 7 or ($fields[2] | test("\\A[0-9]{1,10}\\z") | not)
     or ($fields[2] | tonumber) > 4294967295 then unsupported else . end
| (authority($rrs; reservations)) as $rules
| if $mode == "list" then
    [$rrs | group_by([.name,.type])[] | . as $set | $set[0]
        | select((.type | editable_type) and (.name | protected($rules) | not))
        | {owner:(.name | relative),type} + (snapshot($set) // empty)] | sort_by(.owner,.type)
  else
    normalize($edit[0]; $rules) as $e
    | ($e.owner | absolute) as $name
    | ($rrs | map(select(.name == $name))) as $node
    | (snapshot($node | map(select(.type == $e.type))) // unsupported) as $set
    | ($fields[2] | tonumber) as $serial
    # Compare every unaffected canonical line, including opaque types. The
    # SOA comparison covers all fields other than the serial.
    | [$rrs[] | select(.name != $name or .type != $e.type)
        | if .type == "SOA" then [.name,.ttl,.type,($fields | del(.[2]))] else .line end] as $unchanged
    | if $mode == "inspect" then {$set,$serial,$unchanged}
      elif $e.values != [] and (
        ($e.type == "CNAME" and (any($node[]; .type != "CNAME") or $rules.no_alias[$name]))
        or ($e.type != "CNAME" and $rules.aliases[$name])) then unsupported
      else (($serial + 1) % 4294967296) as $next
        | {set:$set, serial:$next, $unchanged, lines:([
            $rrs[] | if .type == "SOA" then
                [.name, .ttl, "IN", "SOA", ($fields | .[2] = ($next|tostring) | join(" "))] | join(" ")
              elif .name == $name and .type == $e.type then empty
              else .line end
          ] + [$e.values[] | [$name, $e.ttl, "IN", $e.type, (if $e.type == "TXT" then @json else . end)] | join(" ")])}
      end
  end
