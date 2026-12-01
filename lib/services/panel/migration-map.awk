# TinyFileManager lemperfm_1.3.0 accepts a PHP file returning one array.
# Recognize only the literal syntax used by its config and account helper.
# Never evaluate PHP. Diagnostics must never contain the input line.
BEGIN { state = "open" }
function fail() { bad = 1; exit 1 }
{
    sub(/\r$/, "")
    if (length($0) > 8192 || $0 ~ /[\001-\010\013-\037\177]/ || index($0, sprintf("%c", 0))) fail()
    while (length($0)) {
        if (sub(/^[ \t]+/, "")) continue
        if (state == "open") {
            if (!sub(/^<\?php([ \t]+|$)/, "")) fail()
            state = "return"
        } else if (substr($0, 1, 2) == "//") {
            # PHP recognizes a closing tag even inside a line comment.
            if (index($0, "?>")) fail()
            break
        } else if (state == "return" && sub(/^return/, "")) {
            state = "array"
        } else if (state == "array" && sub(/^\[/, "")) {
            state = "key"
        } else if ((state == "key" || state == "comma") && sub(/^\]/, "")) {
            state = "semicolon"
        } else if (state == "key" || state == "value") {
            if (!match($0, /^'[^'\\\t]*'/)) fail()
            literal = substr($0, 2, RLENGTH - 2)
            $0 = substr($0, RLENGTH + 1)
            if (state == "key" && mode == "list") {
                if (!length(literal) || length(literal) > 4096 || seen[literal]++ || ++entries > 512) fail()
                print literal
                state = "comma"
            } else if (state == "key") {
                if (literal !~ /^[a-zA-Z_][a-zA-Z0-9_@.+-]*$/ || length(literal) > 128 ||
                    seen[literal]++ || ++entries > 512) fail()
                key = literal
                state = "arrow"
            } else {
                if (length(literal) > 4096) fail()
                print key "\t" literal
                state = "comma"
            }
        } else if (state == "arrow" && sub(/^=>/, "")) {
            state = "value"
        } else if (state == "comma" && sub(/^,/, "")) {
            state = "key"
        } else if (state == "semicolon" && sub(/^;/, "")) {
            state = "done"
        } else fail()
    }
}
END { if (bad || state != "done") exit 1 }
