`timescale 1ns/1ps
`include "ledger_codes.vh"

// Acceptance for the independent pausable/resumable audit stream.
//
// One on-site pause episode contains exactly three mandatory key events
// (attribution-changing recovery, account close, actual invoice handoff)
// and twenty-one ordinary samples/retransmissions/faults (>8). The ordinary
// per-record window holds four entries, so a precise gap note with sequence
// range and type counts is produced. After resume the bench reconciles the
// presented / still-retained / per-record-unviewable regions against an
// independent golden model, then repeats the identical business script with
// the audit stream running free and compares bill order, payable amounts
// and response/invoice cadence cycle-for-cycle.

module audit_tb;
    `include "harness.svh"

    reg [1023:0] wave_path;
    integer i;
    integer cyc;

    // ---- bus trace monitors (current run) ----
    integer resp_n;
    reg [4:0] resp_op [0:255];
    reg [4:0] resp_st [0:255];
    integer   resp_cyc [0:255];

    integer inv_n;
    integer   inv_cyc [0:15];
    reg [15:0] inv_sess [0:15];
    reg [1:0]  inv_bay [0:15];
    reg [31:0] inv_units [0:15];
    reg [47:0] inv_amt [0:15];

    integer aud_n;
    integer   aud_cyc [0:63];
    reg [159:0] aud_word [0:63];

    // Paused run snapshots.
    integer p_resp_n;
    reg [4:0] p_resp_op [0:255];
    reg [4:0] p_resp_st [0:255];
    integer   p_resp_cyc [0:255];
    integer p_inv_n;
    integer   p_inv_cyc [0:15];
    reg [15:0] p_inv_sess [0:15];
    reg [1:0]  p_inv_bay [0:15];
    reg [31:0] p_inv_units [0:15];
    reg [47:0] p_inv_amt [0:15];

    always @(posedge clk) begin
        if (rst)
            cyc <= 0;
        else
            cyc <= cyc + 1;
    end

    always @(posedge clk) begin
        if (!rst && response_valid && response_ready) begin
            resp_op[resp_n]  = response_op;
            resp_st[resp_n]  = response_status;
            resp_cyc[resp_n] = cyc;
            resp_n = resp_n + 1;
        end
    end

    always @(posedge clk) begin
        if (!rst && invoice_valid && invoice_ready) begin
            inv_cyc[inv_n]   = cyc;
            inv_sess[inv_n]  = invoice_data[15:0];
            inv_bay[inv_n]   = invoice_data[17:16];
            inv_units[inv_n] = invoice_data[99:68];
            inv_amt[inv_n]   = invoice_data[147:100];
            inv_n = inv_n + 1;
        end
    end

    always @(posedge clk) begin
        if (!rst && audit_valid && audit_ready) begin
            aud_cyc[aud_n]  = cyc;
            aud_word[aud_n] = audit_data;
            aud_n = aud_n + 1;
        end
    end

    // A presented (valid && !ready) audit word must never change.
    reg [159:0] held_audit;
    reg         held_seen;
    always @(posedge clk) begin
        if (rst) begin
            held_seen <= 1'b0;
        end else if (audit_valid && !audit_ready) begin
            if (!held_seen) begin
                held_audit <= audit_data;
                held_seen  <= 1'b1;
            end else if (audit_data !== held_audit) begin
                $fatal(1, "held audit record changed at %0t", $time);
            end
        end else begin
            held_seen <= 1'b0;
        end
    end

    task chk_int;
        input integer actual;
        input integer expected;
        input [8*80-1:0] meaning;
        begin
            assertions = assertions + 1;
            if (actual !== expected)
                $fatal(1, "%0s at %0t: got %0d expected %0d",
                       meaning, $time, actual, expected);
        end
    endtask

    task chk_bit;
        input actual;
        input expected;
        input [8*80-1:0] meaning;
        begin
            assertions = assertions + 1;
            if (actual !== expected)
                $fatal(1, "%0s at %0t: got %b expected %b",
                       meaning, $time, actual, expected);
        end
    endtask

    task install_policy;
        input [1:0] bay;
        input [15:0] version;
        input [23:0] cap;
        input [22:0] jump;
        input [4:0] status;
        begin
            transact(`OP_POLICY, bay, 0, {1'b1, jump, cap, version}, status);
        end
    endtask

    task ship_invoice;
        input [159:0] expected;
        begin
            @(negedge clk);
            expect_eq(invoice_valid, 1, "dispatcher has an invoice");
            expect_eq(invoice_data, expected, "pre-edge record stable");
            invoice_ready = 1;
            @(posedge clk);
            #1;
            expect_eq(last_invoice, expected, "receiver accepted exact invoice");
            @(negedge clk);
            invoice_ready = 0;
        end
    endtask

    // ---- Independent golden audit model (mirrors audit_stream policy) ----
    integer g_n;
    reg [159:0] gword [0:127];
    reg [3:0]   gkind [0:127];
    integer oq [0:3];
    integer ow;
    integer on;
    integer kq [0:2];
    integer kw;
    integer kn;
    integer g_gapv;
    integer g_lo;
    integer g_hi;
    integer g_cs;
    integer g_cr;
    integer g_cf;
    integer g_co;
    integer g_kev;

    function [159:0] pack_aud;
        input [31:0] f_seq;
        input [3:0]  f_kind;
        input [1:0]  f_bay;
        input [15:0] f_session;
        input [4:0]  f_status;
        input [23:0] f_units;
        input [7:0]  f_mseq;
        input [7:0]  f_gap;
        input        f_wrap;
        input        f_cap;
        input [47:0] f_amount;
        begin
            pack_aud = 160'b0;
            pack_aud[31:0]    = f_seq;
            pack_aud[35:32]   = f_kind;
            pack_aud[37:36]   = f_bay;
            pack_aud[53:38]   = f_session;
            pack_aud[58:54]   = f_status;
            pack_aud[82:59]   = f_units;
            pack_aud[90:83]   = f_mseq;
            pack_aud[91]      = f_wrap;
            pack_aud[92]      = f_cap;
            pack_aud[100:93]  = f_gap;
            pack_aud[148:101] = f_amount;
        end
    endfunction

    function [159:0] gap_pack;
        input [31:0] lo;
        input [31:0] hi;
        input [15:0] cs;
        input [15:0] cr;
        input [15:0] cf;
        input [15:0] co;
        begin
            gap_pack = 160'b0;
            gap_pack[31:0]    = lo;
            gap_pack[35:32]   = 4'd8;
            gap_pack[63:32]   = lo;
            gap_pack[95:64]   = hi;
            gap_pack[111:96]  = cs;
            gap_pack[127:112] = cr;
            gap_pack[143:128] = cf;
            gap_pack[159:144] = co;
        end
    endfunction

    task model_reset;
        integer j;
        begin
            g_n = 0; ow = 0; on = 0; kw = 0; kn = 0;
            g_gapv = 0; g_lo = 0; g_hi = 0;
            g_cs = 0; g_cr = 0; g_cf = 0; g_co = 0; g_kev = 0;
            for (j = 0; j < 4; j = j + 1) oq[j] = 0;
            for (j = 0; j < 3; j = j + 1) kq[j] = 0;
        end
    endtask

    task model_event;
        input [3:0]  kind;
        input [1:0]  bay;
        input [15:0] sess;
        input [4:0]  st;
        input [23:0] units;
        input [7:0]  mseq;
        input [7:0]  gap;
        input        wrap;
        input        cap;
        input [47:0] amount;
        integer seq;
        integer victim;
        begin
            g_n = g_n + 1;
            seq = g_n;
            gword[g_n] = pack_aud(seq, kind, bay, sess, st, units,
                                  mseq, gap, wrap, cap, amount);
            gkind[g_n] = kind;
            if (kind == 4'd4 || kind == 4'd5 || kind == 4'd6 ||
                kind == 4'd7) begin
                if (kn == 3) begin
                    victim = kq[kw];
                    g_kev = g_kev + 1;
                    kq[kw] = g_n;
                    kw = (kw == 2) ? 0 : kw + 1;
                end else begin
                    kq[kw] = g_n;
                    kw = (kw == 2) ? 0 : kw + 1;
                    kn = kn + 1;
                end
            end else begin
                if (on == 4) begin
                    victim = oq[ow];
                    if (!g_gapv) begin
                        g_gapv = 1;
                        g_lo = victim;
                    end
                    g_hi = victim;
                    case (gkind[victim])
                        4'd1:  g_cs = g_cs + 1;
                        4'd2:  g_cr = g_cr + 1;
                        4'd11: g_cf = g_cf + 1;
                        default: g_co = g_co + 1;
                    endcase
                    oq[ow] = g_n;
                    ow = (ow == 3) ? 0 : ow + 1;
                end else begin
                    oq[ow] = g_n;
                    ow = (ow == 3) ? 0 : ow + 1;
                    on = on + 1;
                end
            end
        end
    endtask

    function integer in_ord;
        input integer seq;
        integer j;
        begin
            in_ord = 0;
            for (j = 0; j < 4; j = j + 1)
                if (oq[j] == seq) in_ord = 1;
        end
    endfunction

    function integer in_key;
        input integer seq;
        integer j;
        begin
            in_key = 0;
            for (j = 0; j < 3; j = j + 1)
                if (kq[j] == seq) in_key = 1;
        end
    endfunction

    task audit_get;
        input [31:0] seq;
        input [4:0]  exp_status;
        input [159:0] exp_rec;
        begin
            transact(`OP_AUDIT_GET, 0, 0, {32'b0, seq}, exp_status);
            expect_eq(result, exp_rec, "AUDIT_GET record");
        end
    endtask

    task read_status;
        begin
            transact(`OP_AUDIT_STATUS, 0, 0, 64'd0, `ST_OK);
        end
    endtask

    // Reconcile every golden sequence at the fixed episode boundary (model
    // state covers sequences 1..28). Identical query schedule in both runs.
    task reconcile;
        input do_pause;
        integer s;
        reg [159:0] exp_gap;
        begin
            read_status();
            if (do_pause) begin
                chk_int(result[31:0], 28, "status newest seq");
                chk_int(result[63:32], 5, "status presented cursor");
                chk_bit(result[64], 1'b0, "resumed after M2");
                chk_bit(result[65], 1'b1, "gap note valid");
                chk_int(result[79:72], 4, "ordinary ring count");
                chk_int(result[87:80], 3, "key ring count");
                chk_int(result[111:96], g_cs + g_cr + g_cf + g_co,
                        "folded ordinary count");
                chk_int(result[127:112], 5, "paused-run stream handed");
                chk_int(result[143:128], 2, "pause/resume control count");
                chk_int(result[159:144], 0, "no protected key eviction");
            end

            exp_gap = gap_pack(g_lo[31:0], g_hi[31:0],
                                g_cs[15:0], g_cr[15:0],
                                g_cf[15:0], g_co[15:0]);
            // Headline exact loss boundary of the single pause episode.
            chk_int(g_lo, 1, "gap range low");
            chk_int(g_hi, 22, "gap range high");
            chk_int(g_cs, 13, "gap accepted-sample count");
            chk_int(g_cr, 3, "gap retransmission count");
            chk_int(g_cf, 2, "gap fault count");
            chk_int(g_co, 3, "gap other-change count");
            $display("Audit pause boundary: loss range [%0d,%0d] type counts sample/retry/fault/other=%0d/%0d/%0d/%0d; key seqs 18/27/28 retained",
                     g_lo, g_hi, g_cs, g_cr, g_cf, g_co);

            for (s = 1; s <= 28; s = s + 1) begin
                if (in_key(s) || in_ord(s))
                    audit_get(s[31:0], `ST_OK, gword[s]);
                else
                    audit_get(s[31:0], `ST_AUDIT_GAP, exp_gap);
            end
            // Gap-note selector and a sequence beyond the evidence horizon.
            audit_get(32'h8000_0001, `ST_OK, exp_gap);
            audit_get(32'd29, `ST_AUDIT_MISS, 160'b0);
            // New opcode body checks.
            transact(`OP_AUDIT_GET, 0, 0, 64'd0, `ST_FORMAT);
            transact(`OP_AUDIT_CTL, 0, 0, 64'd2, `ST_FORMAT);
            transact(`OP_AUDIT_STATUS, 0, 0, 64'd1, `ST_FORMAT);
        end
    endtask

    // One full scenario run. do_pause=1 inserts the audit pause episode and
    // holds the audit collector away; do_pause=0 mirrors the same command
    // schedule with the audit stream free.
    task run_scenario;
        input do_pause;
        reg [159:0] inv1;
        reg [159:0] inv2;
        begin
            reset_bus();
            model_reset();
            resp_n = 0; inv_n = 0; aud_n = 0;
            audit_ready = 1'b1;

            // ---- identical front-desk setup ----
            add_rate(0, 0, 7);
            model_event(4'd3, 2'd0, 16'd0, `ST_OK, 24'd0, 8'd0, 8'd0,
                         1'b0, 1'b0, 48'd0);
            install_policy(0, 0, 200, 4096, `ST_OK);
            expect_eq(result[15:0], 16'd1, "policy revision one");
            model_event(4'd3, 2'd0, 16'd0, `ST_OK, 24'd0, 8'd0, 8'd0,
                         1'b0, 1'b0, 48'd0);
            open_bay(0, 1, 0, 100, 200);
            model_event(4'd3, 2'd0, 16'd1, `ST_OK, 24'd0, 8'd0, 8'd0,
                         1'b0, 1'b0, 48'd0);
            sample(0, 1, 100, 8'd0, 24'd1000, `ST_OK);
            expect_eq(result[34], 1'b1, "first sample is anchor only");
            model_event(4'd1, 2'd0, 16'd1, `ST_OK, result[23:0],
                         request_data[31:24], result[31:24], result[32],
                         result[33], 48'd0);
            repeat (12) @(posedge clk);
            chk_int(aud_n, 4, "pre-pause presented records");
            for (i = 0; i < 4; i = i + 1)
                expect_eq(aud_word[i], gword[i + 1],
                          "pre-pause stream order and content");

            // ---- pause marker (mirrored by a status read in the free run) ----
            if (do_pause) begin
                transact(`OP_AUDIT_CTL, 0, 0, 64'd1, `ST_OK);
                audit_ready = 1'b0;
                #1;
                chk_bit(audit_paused, 1'b1, "pause state asserted");
                chk_bit(audit_valid, 1'b0, "pause gates audit valid");
            end else begin
                transact(`OP_AUDIT_STATUS, 0, 0, 64'd0, `ST_OK);
                chk_bit(result[64], 1'b0, "free run never paused");
            end

            // ---- pause episode: 21 ordinary observations + 3 key events ----
            sample(0, 1, 100, 8'd1, 24'd1010, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd1,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd2, 24'd1020, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd2,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd3, 24'd1030, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd3,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd3, 24'd1030, `ST_RETRY);
            model_event(4'd2, 0, 1, `ST_RETRY, 24'd0, 8'd3, 8'd0, 0, 0, 0);
            sample(0, 1, 100, 8'd4, 24'd1045, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd4,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd5, 24'd1060, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd5,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd6, 24'd1075, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd6,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd7, 24'd1090, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd7,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd7, 24'd1090, `ST_RETRY);
            model_event(4'd2, 0, 1, `ST_RETRY, 24'd0, 8'd7, 8'd0, 0, 0, 0);
            sample(0, 1, 100, 8'd8, 24'd1105, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd8,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd9, 24'd1120, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd9,
                         result[31:24], result[32], result[33], 0);
            // Over-large step quarantines the DUT (fault, ordinary evidence).
            sample(0, 1, 100, 8'd10, 24'd6000, `ST_JUMP);
            model_event(4'd11, 0, 1, `ST_JUMP, 24'd0, 8'd10, 8'd0, 0, 0, 0);
            sample(0, 1, 100, 8'd11, 24'd6010, `ST_HELD);
            model_event(4'd11, 0, 1, `ST_HELD, 24'd0, 8'd11, 8'd0, 0, 0, 0);
            // Key event 1: attribution-changing recovery with a new anchor.
            transact(`OP_RESYNC, 0, 1,
                     sample_payload(100, 8'd12, 24'd6100), `ST_OK);
            expect_eq(result[31:0], {8'd12, 24'd6100}, "recovery anchor");
            model_event(4'd7, 0, 1, `ST_OK, 24'd6100, 8'd12, 8'd0, 0, 0, 0);
            sample(0, 1, 100, 8'd13, 24'd6110, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd13,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd13, 24'd6110, `ST_RETRY);
            model_event(4'd2, 0, 1, `ST_RETRY, 24'd0, 8'd13, 8'd0, 0, 0, 0);
            sample(0, 1, 100, 8'd14, 24'd6125, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd14,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd15, 24'd6140, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd15,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd16, 24'd6155, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd16,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd16, 24'd6155, `ST_RETRY);
            model_event(4'd2, 0, 1, `ST_RETRY, 24'd0, 8'd16, 8'd0, 0, 0, 0);
            sample(0, 1, 100, 8'd17, 24'd6170, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd17,
                         result[31:24], result[32], result[33], 0);
            sample(0, 1, 100, 8'd18, 24'd6185, `ST_OK);
            model_event(4'd1, 0, 1, `ST_OK, result[23:0], 8'd18,
                         result[31:24], result[32], result[33], 0);

            // Key event 2: close with 205 units x price 7 = 1435, partial
            // (quarantine happened) and reminder reached.
            transact(`OP_FINISH, 0, 1, 64'd0, `ST_OK);
            inv1 = result;
            check_invoice(inv1 & {8'b0, {152{1'b1}}}, 0, 1, 1, 7,
                          205, 1435, 3'b110);
            expect_eq(inv1[159:152], 8'd1, "invoice1 policy version byte");
            model_event(4'd4, 0, 1, `ST_OK, inv1[91:68], 8'd0, 8'd0,
                         1'b0, 1'b0, inv1[147:100]);
            // Key event 3: the billing outlet keeps its normal cadence and
            // actually hands the voucher to the billing consumer DURING pause.
            ship_invoice(inv1);
            model_event(4'd6, 0, 1, `ST_OK, inv1[91:68], 8'd0, 8'd0,
                         1'b0, 1'b0, inv1[147:100]);

            // ---- resume marker ----
            if (do_pause) begin
                transact(`OP_AUDIT_CTL, 0, 0, 64'd0, `ST_OK);
                audit_ready = 1'b1;
            end else begin
                transact(`OP_AUDIT_STATUS, 0, 0, 64'd0, `ST_OK);
            end
            // Identical settling delay in both runs; in the paused run the
            // first posedge after ready pops the held episode record (s5).
            repeat (8) @(posedge clk);
            if (do_pause) begin
                chk_int(aud_n, 5, "post-resume streamed held record");
                expect_eq(aud_word[4], gword[5],
                          "resume delivers the held first episode record");
            end

            // ---- three-region reconciliation (identical query schedule) ----
            reconcile(do_pause);

            // ---- second lifecycle after reconciliation: richer bill order ----
            open_bay(0, 2, 0, 100, 200);
            model_event(4'd3, 0, 2, `ST_OK, 24'd0, 8'd0, 8'd0, 0, 0, 0);
            sample(0, 2, 100, 8'd0, 24'd2000, `ST_OK);
            model_event(4'd1, 0, 2, `ST_OK, result[23:0], 8'd0,
                         result[31:24], result[32], result[33], 0);
            sample(0, 2, 100, 8'd1, 24'd2050, `ST_OK);
            model_event(4'd1, 0, 2, `ST_OK, result[23:0], 8'd1,
                         result[31:24], result[32], result[33], 0);
            transact(`OP_FINISH, 0, 2, 64'd0, `ST_OK);
            inv2 = result;
            check_invoice(inv2 & {8'b0, {152{1'b1}}}, 0, 2, 1, 7,
                          50, 350, 3'b000);
            expect_eq(inv2[159:152], 8'd1, "invoice2 policy version byte");
            model_event(4'd4, 0, 2, `ST_OK, inv2[91:68], 8'd0, 8'd0,
                         1'b0, 1'b0, inv2[147:100]);
            ship_invoice(inv2);
            model_event(4'd6, 0, 2, `ST_OK, inv2[91:68], 8'd0, 8'd0,
                         1'b0, 1'b0, inv2[147:100]);
            repeat (6) @(posedge clk);

            if (!do_pause) begin
                // Free run: the stream delivered every evidence record in order.
                chk_int(aud_n, g_n, "free run streams every event");
                for (i = 0; i < g_n; i = i + 1)
                    expect_eq(aud_word[i], gword[i + 1],
                              "free-run stream ordering and content");
            end else begin
                // Snapshot the paused run traces for the cross-run comparison.
                p_resp_n = resp_n;
                for (i = 0; i < resp_n; i = i + 1) begin
                    p_resp_op[i]  = resp_op[i];
                    p_resp_st[i]  = resp_st[i];
                    p_resp_cyc[i] = resp_cyc[i];
                end
                p_inv_n = inv_n;
                for (i = 0; i < inv_n; i = i + 1) begin
                    p_inv_cyc[i]   = inv_cyc[i];
                    p_inv_sess[i]  = inv_sess[i];
                    p_inv_bay[i]   = inv_bay[i];
                    p_inv_units[i] = inv_units[i];
                    p_inv_amt[i]   = inv_amt[i];
                end
            end
        end
    endtask

    // Independent pause-gate / held-stability check with its own reset.
    task output_gate_check;
        integer before_n;
        begin
            reset_bus();
            audit_ready = 1'b0;
            add_rate(0, 0, 5);
            repeat (6) @(posedge clk);
            chk_bit(audit_valid, 1'b1, "backpressured audit record visible");
            chk_bit(audit_paused, 1'b0, "running before pause");
            before_n = aud_n;
            repeat (5) @(posedge clk);
            chk_int(aud_n, before_n, "no audit transfer without ready");
            audit_ready = 1'b1;
            repeat (4) @(posedge clk);
            chk_int(aud_n, before_n + 1, "held record handed after ready");
            expect_eq(aud_word[aud_n - 1][31:0], 32'd1, "first audit seq");

            transact(`OP_AUDIT_CTL, 0, 0, 64'd1, `ST_OK);
            chk_bit(audit_paused, 1'b1, "gate pause latched");
            add_rate(1, 0, 9);
            repeat (6) @(posedge clk);
            chk_bit(audit_valid, 1'b0, "paused output hidden");
            chk_int(aud_n, before_n + 1, "paused stream does not transfer");
            transact(`OP_AUDIT_CTL, 0, 0, 64'd0, `ST_OK);
            repeat (6) @(posedge clk);
            chk_bit(audit_paused, 1'b0, "gate resume");
            chk_int(aud_n, before_n + 2, "resume delivers paused record");
            expect_eq(aud_word[aud_n - 1][31:0], 32'd2, "second audit seq");
            expect_eq(aud_word[aud_n - 1][35:32], 4'd3,
                      "rate write classified ordinary other");
            $display("Audit gate: backpressure stability, pause hiding and resume delivery verified");
        end
    endtask

    initial begin
        if ($value$plusargs("vcd=%s", wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(1, audit_tb);
        end
        run_scenario(1'b1);
        run_scenario(1'b0);

        // ---- Cross-run consistency: same DUT, pause vs free ----
        chk_int(resp_n, p_resp_n, "equal response transaction count");
        for (i = 0; i < resp_n; i = i + 1) begin
            chk_int(resp_cyc[i], p_resp_cyc[i], "response cadence cycle");
            chk_int(resp_st[i], p_resp_st[i], "response status sequence");
            if (p_resp_op[i] <= 5'd15 && resp_op[i] <= 5'd15)
                chk_int(resp_op[i], p_resp_op[i], "business opcode order");
        end
        chk_int(inv_n, p_inv_n, "equal invoice count");
        for (i = 0; i < inv_n; i = i + 1) begin
            chk_int(inv_cyc[i], p_inv_cyc[i], "invoice handoff cadence");
            chk_int(inv_sess[i], p_inv_sess[i], "invoice session order");
            chk_int(inv_bay[i], p_inv_bay[i], "invoice bay order");
            chk_int(inv_units[i], p_inv_units[i], "invoice energy identical");
            chk_int(inv_amt[i], p_inv_amt[i], "invoice payable identical");
        end
        // The two billing vouchers of the script.
        chk_int(inv_n, 2, "two bills per run");
        chk_int(inv_amt[0], 1435, "first bill amount 205*7");
        chk_int(inv_amt[1], 350, "second bill amount 50*7");

        output_gate_check();

        $display("PASS audit: %0d assertions", assertions);
        $finish;
    end
endmodule
