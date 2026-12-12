# 审计流 VCD 总线证据检查：
#  - 暂停期间 audit_paused=1 时 audit_valid 必须为 0（暂停门控）；
#  - audit_valid=1 且 audit_ready=0 期间，已呈现的 audit_data 必须稳定；
#  - 统计审计握手次数并确认关键信号都被波形记录。
# 语义顺序与三段范围由 tests/audit_tb.sv 的自校验黄金模型负责。
function fail(message) {
    print "audit VCD failed at " time ": " message > "/dev/stderr"
    failed = 1
    exit 1
}

function edge(    key) {
    if (old["clk"] == "0" && value["clk"] == "1") {
        edges++
        if (old["rst"] == "1") {
            held = 0
        } else {
            if (old["audit_paused"] == "1" && old["audit_valid"] == "1")
                fail("pre-edge audit valid asserted while paused")
            if (value["audit_paused"] == "1" && value["audit_valid"] == "1")
                fail("post-edge audit valid asserted while paused")
            if (old["audit_valid"] == "1" && old["audit_ready"] == "1")
                handed++
            if (old["audit_valid"] == "1" && old["audit_ready"] == "0") {
                if (("d" old["audit_data"]) != ("d" value["audit_data"]) ||
                    value["audit_valid"] != "1")
                    fail("held audit record changed before handshake")
                held++
            }
        }
    }
    for (key in value)
        old[key] = value[key]
}

BEGIN {
    split("clk rst audit_valid audit_ready audit_data audit_paused", wanted, " ")
    for (i in wanted)
        names[wanted[i]] = 1
}
$1 == "$var" && $5 in names { id[$4] = $5; seen[$5] = 1; next }
/^#/ {
    if (started)
        edge()
    time = substr($0, 2)
    started = 1
    next
}
/^b/ && $2 in id {
    value[id[$2]] = substr($1, 2)
    next
}
/^[01xz]/ {
    token = substr($1, 2)
    if (token in id)
        value[id[token]] = substr($1, 1, 1)
}
END {
    if (failed)
        exit 1
    for (name in names)
        if (!(name in seen))
            fail("missing audit signal " name)
    edge()
    if (handed < 40)
        fail("too few audit handshakes: " handed)
    printf "VCD audit evidence: edges=%d audit_handshakes=%d held_cycles=%d\n",
           edges, handed, held
}
