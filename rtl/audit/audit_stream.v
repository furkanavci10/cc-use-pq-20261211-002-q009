
`include "ledger_codes.vh"

// Independent acceptance audit stream, parallel to the billing (invoice)
// path. The command bus never waits for this module: every tapped evidence
// event is recorded on the accepting clock edge.
//
// Evidence sequence space is monotonic (one number per tapped event).
// Retention is class separated and bounded:
//   ord_mem - newest O_DEPTH ordinary records (accepted samples,
//             retransmissions, fault/denied observations and other change
//             requests), stored as the low 101 bits of the packed record;
//   key_mem - newest K_DEPTH protected key events (account close/cancel,
//             actual invoice handoff and attribution-changing recovery),
//             stored as the low 149 bits (includes the 48-bit amount).
// Ordinary evictions are folded into one consolidated gap note carrying the
// exact global sequence range and per-type saturation counts; key evictions
// are counted separately.
//
// The audit output port is a single stable held slot with valid/ready
// handshake (the presented word never changes while valid && !ready).
// AUDIT_CTL pauses/resumes the output gate: while paused audit_valid is low
// and no handshake completes, while recording and retention continue.
// AUDIT_STATUS reports cursors/counts; AUDIT_GET reads a retained record, the
// gap note (data bit 31) or a gap/miss verdict.

module audit_stream (
    input  wire        clk,
    input  wire        rst,
    // Accepted business-command tap (opcodes 1..15; audit-plane commands are
    // handled by the control/query ports and do not consume evidence seqs).
    input  wire        cmd_push,
    input  wire [4:0] cmd_op,
    input  wire [1:0] cmd_bay,
    input  wire [15:0] cmd_session,
    input  wire [4:0] cmd_status,
    input  wire [23:0] cmd_units,
    input  wire [7:0] cmd_mseq,
    input  wire [7:0] cmd_gap,
    input  wire        cmd_wrap,
    input  wire        cmd_cap,
    input  wire [47:0] cmd_amount,
    // Pause/resume control acceptance.
    input  wire        ctl_fire,
    input  wire        ctl_pause,
    // Actual invoice handoff tap (invoice_valid && invoice_ready).
    input  wire        hand_push,
    input  wire [1:0]  hand_bay,
    input  wire [15:0] hand_session,
    input  wire [23:0] hand_units,
    input  wire [47:0] hand_amount,
    // AUDIT_STATUS view.
    output reg  [159:0] status_view,
    // AUDIT_GET combinational read. get_seq[31] selects the gap note.
    input  wire [31:0] get_seq,
    output reg  [4:0]  get_status,
    output reg  [159:0] get_record,
    // Independent pausable audit output stream.
    output wire        audit_valid,
    input  wire        audit_ready,
    output wire [159:0] audit_data,
    output wire        audit_paused
);
    localparam [3:0] K_SAMPLE   = 4'd1;
    localparam [3:0] K_RETRY    = 4'd2;
    localparam [3:0] K_OTHER    = 4'd3;
    localparam [3:0] K_CLOSE    = 4'd4;
    localparam [3:0] K_CANCEL   = 4'd5;
    localparam [3:0] K_HAND     = 4'd6;
    localparam [3:0] K_RECOVER  = 4'd7;
    localparam [3:0] K_GAP      = 4'd8;
    localparam [3:0] K_FAULT    = 4'd11;

    localparam integer O_DEPTH = 4;
    localparam integer K_DEPTH = 3;
    localparam [3:0]  O_N      = 4'd4;
    localparam [2:0]  K_N      = 3'd3;

    reg [31:0] seq_last;
    reg        paused;
    reg [7:0]  ctl_count;
    reg [7:0]  stream_handed;
    reg [31:0] presented_seq;
    reg [7:0]  ord_evicted;
    reg [7:0]  key_evicted;

    reg [100:0] ord_mem [0:O_DEPTH-1];
    reg [1:0]   ord_w;
    reg [3:0]   ord_n;

    reg [148:0] key_mem [0:K_DEPTH-1];
    reg [1:0]   key_w;
    reg [2:0]   key_n;

    reg         gap_v;
    reg [31:0]  gap_lo;
    reg [31:0]  gap_hi;
    reg [7:0]   g_sample;
    reg [7:0]   g_retry;
    reg [7:0]   g_fault;
    reg [7:0]   g_other;

    reg [159:0] hold_word;
    reg         hold_valid;

    integer ai;

    function [7:0] sat8;
        input [7:0] previous;
        begin
            sat8 = (previous == 8'hff) ? previous : previous + 8'd1;
        end
    endfunction

    function [7:0] sat8_add;
        input [7:0] previous;
        input [2:0] extra;
        reg [9:0]   sum;
        begin
            sum = {2'b0, previous} + {7'b0, extra};
            sat8_add = sum[8] ? 8'hff : sum[7:0];
        end
    endfunction

    // Full packed audit record (used for the stream hold and as the source
    // slices for the compact ring stores):
    //  [31:0]   global audit sequence (gap notes carry range start here)
    //  [35:32]  kind
    //  [37:36]  bay
    //  [53:38]  session id
    //  [58:54]  verdict/status code
    //  [82:59]  24-bit units / table value
    //  [90:83]  meter sequence byte
    //  [91]     wrap, [92] reminder crossing, [100:93] sequence gap
    //  [148:101] 48-bit payable amount (close/cancel/handoff)
    function [159:0] encode_record;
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
            encode_record = 160'b0;
            encode_record[31:0]    = f_seq;
            encode_record[35:32]   = f_kind;
            encode_record[37:36]   = f_bay;
            encode_record[53:38]   = f_session;
            encode_record[58:54]   = f_status;
            encode_record[82:59]   = f_units;
            encode_record[90:83]   = f_mseq;
            encode_record[91]      = f_wrap;
            encode_record[92]      = f_cap;
            encode_record[100:93]  = f_gap;
            encode_record[148:101] = f_amount;
        end
    endfunction

    // Gap note payload:
    //  [63:32] lo, [95:64] hi (global sequences of coalesced ordinary
    //  records); [111:96] accepted samples, [127:112] retransmissions,
    //  [143:128] fault/denied observations, [159:144] other changes.
    function [159:0] gap_note;
        begin
            gap_note = 160'b0;
            gap_note[31:0]    = gap_lo;
            gap_note[35:32]   = K_GAP;
            gap_note[63:32]   = gap_lo;
            gap_note[95:64]   = gap_hi;
            gap_note[111:96]  = {8'b0, g_sample};
            gap_note[127:112] = {8'b0, g_retry};
            gap_note[143:128] = {8'b0, g_fault};
            gap_note[159:144] = {8'b0, g_other};
        end
    endfunction

    // Compact ring scans. The compact words keep the low packed layout, so
    // the sequence tag is always at [31:0] and kind at [35:32].
    function [100:0] find_ord;
        input [31:0] f_seq;
        reg [100:0]  found;
        integer j;
        begin
            found = 101'b0;
            for (j = 0; j < O_DEPTH; j = j + 1)
                if (ord_mem[j][31:0] == f_seq)
                    found = ord_mem[j];
            find_ord = found;
        end
    endfunction

    function [148:0] find_key;
        input [31:0] f_seq;
        reg [148:0]  found;
        integer j;
        begin
            found = 149'b0;
            for (j = 0; j < K_DEPTH; j = j + 1)
                if (key_mem[j][31:0] == f_seq)
                    found = key_mem[j];
            find_key = found;
        end
    endfunction

    wire [100:0] ord_hit = find_ord(get_seq);
    wire [148:0] key_hit = find_key(get_seq);

    reg [3:0] cmd_kind;
    reg       cmd_protected;
    always @* begin
        cmd_kind = K_OTHER;
        case (cmd_op)
            `OP_RESYNC:
                cmd_kind = (cmd_status == `ST_OK) ? K_RECOVER : K_FAULT;
            `OP_FINISH:
                cmd_kind = (cmd_status == `ST_OK) ? K_CLOSE : K_OTHER;
            `OP_CANCEL:
                cmd_kind = (cmd_status == `ST_OK) ? K_CANCEL : K_OTHER;
            `OP_SAMPLE: begin
                if (cmd_status == `ST_OK)
                    cmd_kind = K_SAMPLE;
                else if (cmd_status == `ST_RETRY)
                    cmd_kind = K_RETRY;
                else
                    cmd_kind = K_FAULT;
            end
            default: cmd_kind = K_OTHER;
        endcase
        cmd_protected = (cmd_kind >= K_CLOSE && cmd_kind <= K_RECOVER);
    end

    // On a same-edge command+handoff collision the handoff (old voucher) is
    // ordered first and the command effect second.
    wire [31:0] hand_seq = seq_last + 32'd1;
    wire [31:0] cmd_seq  = hand_seq + {31'b0, hand_push};

    wire [159:0] hand_word = encode_record(
        hand_seq, K_HAND, hand_bay, hand_session, `ST_OK,
        hand_units, 8'b0, 8'b0, 1'b0, 1'b0, hand_amount);
    wire [159:0] cmd_word = encode_record(
        cmd_seq, cmd_kind, cmd_bay, cmd_session, cmd_status,
        cmd_units, cmd_mseq, cmd_gap, cmd_wrap, cmd_cap, cmd_amount);

    // Ordered event positions for the stream slot and protected key ring.
    wire        p0_exists = hand_push || cmd_push;
    wire        p1_exists  = hand_push && cmd_push;
    wire [159:0] p0_word   = hand_push ? hand_word : cmd_word;

    // Protected key append list (handoff first on a collision).
    wire        kpush0 = hand_push || (cmd_push && cmd_protected);
    wire        kpush1 = hand_push && cmd_push && cmd_protected;
    wire [1:0]  knum   = kpush1 ? 2'd2 : (kpush0 ? 2'd1 : 2'd0);
    wire [148:0] kword0 = p0_word[148:0];
    wire [148:0] kword1 = cmd_word[148:0];
    // Modulo-K_DEPTH (three) pointer for the protected key ring.
    wire [2:0]  key_w_sum  = {1'b0, key_w} + {1'b0, knum};
    wire [2:0]  key_w_wrap = key_w_sum - {1'b0, K_N};
    wire [1:0]  key_w1     = (key_w == 2'd2) ? 2'd0 : key_w + 2'd1;
    wire [1:0]  key_w_next = (key_w_sum >= {1'b0, K_N}) ?
                             key_w_wrap[1:0] : key_w + knum;

    // Output stream handshake. Pause hides valid so no handshake can complete
    // while paused; the held word remains stable until a real handshake.
    wire        hold_pop = audit_valid && audit_ready;
    assign      audit_valid = !rst && !paused && hold_valid;
    assign      audit_data  = hold_valid ? hold_word : 160'b0;
    assign      audit_paused = paused;
    wire        hold_load = p0_exists && (!hold_valid || hold_pop);

    // Status page.
    always @* begin
        status_view = 160'b0;
        status_view[31:0]    = seq_last;
        status_view[63:32]   = presented_seq;
        status_view[64]      = paused;
        status_view[65]      = gap_v;
        status_view[66]      = hold_valid;
        status_view[79:72]   = {2'b0, ord_n};
        status_view[87:80]   = {5'b0, key_n};
        status_view[111:96]  = {8'b0, ord_evicted};
        status_view[127:112] = {8'b0, stream_handed};
        status_view[143:128] = {8'b0, ctl_count};
        status_view[159:144] = {8'b0, key_evicted};
    end

    // Sequence-addressed read across the class rings, then the gap note.
    always @* begin : audit_read
        get_status = `ST_EVENT;
        get_record = 160'b0;
        if (get_seq[31]) begin
            if (gap_v) begin
                get_status = `ST_OK;
                get_record = gap_note();
            end
        end else if (get_seq != 32'b0 && ord_hit[31:0] != 32'b0) begin
            get_status = `ST_OK;
            get_record = {59'b0, ord_hit};
        end else if (get_seq != 32'b0 && key_hit[31:0] != 32'b0) begin
            get_status = `ST_OK;
            get_record = {11'b0, key_hit};
        end else if (gap_v && get_seq >= gap_lo && get_seq <= gap_hi) begin
            get_status = `ST_AUDIT_GAP;
            get_record = gap_note();
        end else begin
            get_status = `ST_AUDIT_MISS;
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            seq_last <= 32'b0;
            paused <= 1'b0;
            ctl_count <= 8'b0;
            stream_handed <= 8'b0;
            presented_seq <= 32'b0;
            ord_evicted <= 8'b0;
            key_evicted <= 8'b0;
            ord_w <= 2'b0;
            ord_n <= 4'b0;
            key_w <= 2'b0;
            key_n <= 3'b0;
            gap_v <= 1'b0;
            gap_lo <= 32'b0;
            gap_hi <= 32'b0;
            g_sample <= 8'b0;
            g_retry <= 8'b0;
            g_fault <= 8'b0;
            g_other <= 8'b0;
            hold_word <= 160'b0;
            hold_valid <= 1'b0;
            for (ai = 0; ai < O_DEPTH; ai = ai + 1)
                ord_mem[ai] <= 101'b0;
            for (ai = 0; ai < K_DEPTH; ai = ai + 1)
                key_mem[ai] <= 149'b0;
        end else begin
            if (ctl_fire) begin
                paused <= ctl_pause;
                ctl_count <= sat8(ctl_count);
            end

            if (p0_exists || p1_exists)
                seq_last <= seq_last + {30'b0, p1_exists, p0_exists};

            // Ordinary ring append with gap folding of the oldest victim.
            if (cmd_push && !cmd_protected) begin
                if (ord_n == O_N) begin
                    // The slot at ord_w is the oldest retained ordinary item.
                    if (!gap_v) begin
                        gap_v <= 1'b1;
                        gap_lo <= ord_mem[ord_w][31:0];
                    end
                    gap_hi <= ord_mem[ord_w][31:0];
                    case (ord_mem[ord_w][35:32])
                        K_SAMPLE: g_sample <= sat8(g_sample);
                        K_RETRY:  g_retry  <= sat8(g_retry);
                        K_FAULT:  g_fault  <= sat8(g_fault);
                        default:  g_other  <= sat8(g_other);
                    endcase
                    ord_evicted <= sat8(ord_evicted);
                end else begin
                    ord_n <= ord_n + 4'd1;
                end
                ord_mem[ord_w] <= cmd_word[100:0];
                ord_w <= ord_w + 2'd1;
            end

            // Protected key ring (up to two appends on a collision edge).
            // K_DEPTH is three, so the write pointer wraps modulo three.
            if (knum != 2'd0) begin
                key_mem[key_w] <= kword0;
                if (knum == 2'd2)
                    key_mem[key_w1] <= kword1;
                if ({1'b0, key_n} + {1'b0, knum} > {1'b0, K_N}) begin
                    key_evicted <= sat8_add(
                        key_evicted, key_n + {1'b0, knum} - K_N);
                    key_n <= K_N;
                end else begin
                    key_n <= key_n + {1'b0, knum};
                end
                key_w <= key_w_next;
            end

            // Single stable output slot: consume on handshake and load the
            // first ordered event whenever the slot is free (same-edge
            // replace is allowed).
            if (hold_pop) begin
                stream_handed <= sat8(stream_handed);
                presented_seq <= hold_word[31:0];
            end
            if (hold_load) begin
                hold_word <= p0_word;
                hold_valid <= 1'b1;
            end else if (hold_pop) begin
                hold_valid <= 1'b0;
            end
        end
    end
endmodule
