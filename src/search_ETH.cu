// กู้คีย์ Ethereum ที่หายบางตัว (รู้ตำแหน่ง และรู้แอดเดรสของกระเป๋า)
// GPU: nvcc -O3 -o recover_gpu recover_gpu.cu
// CPU (ไว้ทดสอบ): g++ -O3 -x c++ -o recover_cpu recover_gpu.cu
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <ctype.h>
#include <chrono>

#ifdef __CUDACC__
#define HD __host__ __device__
#else
#define HD
#endif

typedef struct { uint32_t v[8]; } fe;            // ค่า mod p, limb ต่ำก่อน
typedef struct { fe x, y; } affine;
typedef struct { fe x, y, z; int inf; } jac;

// ---------- เลขคณิต mod p = 2^256 - 2^32 - 977 ----------
HD static int add_k(fe *r, uint64_t m) {          // r += m * (2^32 + 977)
    uint64_t c = (uint64_t)r->v[0] + m * 977; r->v[0] = (uint32_t)c; c >>= 32;
    c += (uint64_t)r->v[1] + m;              r->v[1] = (uint32_t)c; c >>= 32;
    for (int i = 2; i < 8; i++) { c += r->v[i]; r->v[i] = (uint32_t)c; c >>= 32; }
    return (int)c;
}
HD static void normalize(fe *r) {                 // ถ้า r >= p ให้ลบ p
    fe t = *r;
    if (add_k(&t, 1)) *r = t;
}
HD static fe fadd(fe a, fe b) {
    fe r; uint64_t c = 0;
    for (int i = 0; i < 8; i++) { c += (uint64_t)a.v[i] + b.v[i]; r.v[i] = (uint32_t)c; c >>= 32; }
    if (c) add_k(&r, 1); else normalize(&r);
    return r;
}
HD static fe fsub(fe a, fe b) {
    fe r; uint64_t borrow = 0;
    for (int i = 0; i < 8; i++) {
        uint64_t d = (uint64_t)a.v[i] - b.v[i] - borrow;
        r.v[i] = (uint32_t)d; borrow = d >> 63;
    }
    if (borrow) {                                  // r -= (2^32 + 977)
        const uint32_t k[8] = {977, 1, 0, 0, 0, 0, 0, 0};
        uint64_t bw = 0;
        for (int i = 0; i < 8; i++) {
            uint64_t d = (uint64_t)r.v[i] - k[i] - bw;
            r.v[i] = (uint32_t)d; bw = d >> 63;
        }
    }
    return r;
}
HD static fe fmul(fe a, fe b) {
    uint32_t t[16] = {0};
    for (int i = 0; i < 8; i++) {
        uint64_t c = 0;
        for (int j = 0; j < 8; j++) {
            c += (uint64_t)a.v[i] * b.v[j] + t[i + j];
            t[i + j] = (uint32_t)c; c >>= 32;
        }
        t[i + 8] = (uint32_t)c;
    }
    fe r; uint64_t c = 0;
    for (int i = 0; i < 8; i++) {
        c += (uint64_t)t[i] + (uint64_t)t[8 + i] * 977 + (i ? t[7 + i] : 0);
        r.v[i] = (uint32_t)c; c >>= 32;
    }
    if (add_k(&r, c + t[15])) add_k(&r, 1);
    normalize(&r);
    return r;
}
HD static fe fsqn(fe a, int n) { while (n--) a = fmul(a, a); return a; }
HD static fe finv(fe a) {                          // a^(p-2)
    fe x2 = fmul(fsqn(a, 1), a),      x3 = fmul(fsqn(x2, 1), a);
    fe x6 = fmul(fsqn(x3, 3), x3),    x9 = fmul(fsqn(x6, 3), x3);
    fe x11 = fmul(fsqn(x9, 2), x2),   x22 = fmul(fsqn(x11, 11), x11);
    fe x44 = fmul(fsqn(x22, 22), x22), x88 = fmul(fsqn(x44, 44), x44);
    fe x176 = fmul(fsqn(x88, 88), x88), x220 = fmul(fsqn(x176, 44), x44);
    fe t = fmul(fsqn(x220, 3), x3);
    t = fmul(fsqn(t, 23), x22);
    t = fmul(fsqn(t, 5), a);
    t = fmul(fsqn(t, 3), x2);
    return fmul(fsqn(t, 2), a);
}
HD static int fzero(fe a) { uint32_t o = 0; for (int i = 0; i < 8; i++) o |= a.v[i]; return !o; }

// ---------- จุดบนเส้นโค้ง secp256k1 ----------
HD static jac jdouble(jac p) {
    if (p.inf) return p;
    fe A = fmul(p.x, p.x), B = fmul(p.y, p.y), C = fmul(B, B);
    fe s = fadd(p.x, B);
    fe D = fsub(fsub(fmul(s, s), A), C); D = fadd(D, D);
    fe E = fadd(fadd(A, A), A);
    jac r; r.inf = 0;
    r.x = fsub(fmul(E, E), fadd(D, D));
    fe C8 = fadd(C, C); C8 = fadd(C8, C8); C8 = fadd(C8, C8);
    r.y = fsub(fmul(E, fsub(D, r.x)), C8);
    fe yz = fmul(p.y, p.z); r.z = fadd(yz, yz);
    return r;
}
HD static jac jadd(jac p, affine q) {
    if (p.inf) { jac r = {q.x, q.y, {{1}}, 0}; return r; }
    fe zz = fmul(p.z, p.z);
    fe H = fsub(fmul(q.x, zz), p.x);
    fe R = fsub(fmul(q.y, fmul(p.z, zz)), p.y);
    if (fzero(H)) {
        if (fzero(R)) return jdouble(p);
        p.inf = 1; return p;
    }
    fe HH = fmul(H, H), HHH = fmul(H, HH), V = fmul(p.x, HH);
    jac r; r.inf = 0;
    r.x = fsub(fsub(fmul(R, R), HHH), fadd(V, V));
    r.y = fsub(fmul(R, fsub(V, r.x)), fmul(p.y, HHH));
    r.z = fmul(p.z, H);
    return r;
}
HD static affine to_affine(jac p) {
    fe zi = finv(p.z), zi2 = fmul(zi, zi);
    affine a = { fmul(p.x, zi2), fmul(p.y, fmul(zi2, zi)) };
    return a;
}

// ---------- Keccak-256 ของ public key 64 ไบต์ ----------
HD static uint64_t rol(uint64_t x, int n) { return (x << n) | (x >> (64 - n)); }
HD static uint64_t lane(const fe *a, int i) {      // 8 ไบต์ลำดับที่ i (big-endian) อ่านแบบ little-endian
    uint64_t w = ((uint64_t)a->v[7 - 2 * i] << 32) | a->v[6 - 2 * i], r = 0;
    for (int b = 0; b < 8; b++) r = (r << 8) | ((w >> (8 * b)) & 0xff);
    return r;
}
HD static void eth_address(const affine *p, uint8_t out[20]) {
    const uint64_t RC[24] = {
        0x0000000000000001ULL,0x0000000000008082ULL,0x800000000000808aULL,0x8000000080008000ULL,
        0x000000000000808bULL,0x0000000080000001ULL,0x8000000080008081ULL,0x8000000000008009ULL,
        0x000000000000008aULL,0x0000000000000088ULL,0x0000000080008009ULL,0x000000008000000aULL,
        0x000000008000808bULL,0x800000000000008bULL,0x8000000000008089ULL,0x8000000000008003ULL,
        0x8000000000008002ULL,0x8000000000000080ULL,0x000000000000800aULL,0x800000008000000aULL,
        0x8000000080008081ULL,0x8000000000008080ULL,0x0000000080000001ULL,0x8000000080008008ULL};
    const int ROT[24] = {1,3,6,10,15,21,28,36,45,55,2,14,27,41,56,8,25,43,62,18,39,61,20,44};
    const int PI[24]  = {10,7,11,17,18,3,5,16,8,21,24,4,15,23,19,13,12,2,20,14,22,9,6,1};
    uint64_t s[25] = {0}, c[5];
    for (int i = 0; i < 4; i++) { s[i] = lane(&p->x, i); s[4 + i] = lane(&p->y, i); }
    s[8] = 0x01; s[16] = 0x8000000000000000ULL;
    for (int round = 0; round < 24; round++) {
        for (int i = 0; i < 5; i++) c[i] = s[i] ^ s[i+5] ^ s[i+10] ^ s[i+15] ^ s[i+20];
        for (int i = 0; i < 5; i++) {
            uint64_t d = c[(i + 4) % 5] ^ rol(c[(i + 1) % 5], 1);
            for (int j = 0; j < 25; j += 5) s[j + i] ^= d;
        }
        uint64_t t = s[1];
        for (int i = 0; i < 24; i++) { uint64_t n = s[PI[i]]; s[PI[i]] = rol(t, ROT[i]); t = n; }
        for (int j = 0; j < 25; j += 5) {
            for (int i = 0; i < 5; i++) c[i] = s[j + i];
            for (int i = 0; i < 5; i++) s[j + i] = c[i] ^ (~c[(i + 1) % 5] & c[(i + 2) % 5]);
        }
        s[0] ^= RC[round];
    }
    for (int i = 0; i < 20; i++) out[i] = (uint8_t)(s[(12 + i) / 8] >> (8 * ((12 + i) % 8)));
}

// ---------- ทดสอบคีย์หนึ่งตัว ----------
typedef struct { jac base; int holes; int pos[16]; uint8_t target[20]; } job;

HD static int check(const job *J, const affine *table, uint64_t idx) {
    jac p = J->base;
    for (int h = 0; h < J->holes; h++) {
        int d = (int)((idx >> (4 * h)) & 15);
        if (d) p = jadd(p, table[J->pos[h] * 16 + d]);
    }
    if (p.inf) return 0;
    affine a = to_affine(p);
    uint8_t addr[20];
    eth_address(&a, addr);
    for (int i = 0; i < 20; i++) if (addr[i] != J->target[i]) return 0;
    return 1;
}

#ifdef __CUDACC__
#define BLOCK 256
#define BATCH (1u << 20)
__global__ void search(job J, const affine *table, uint64_t start, uint64_t count,
                       unsigned long long *found) {
    uint64_t offset = (uint64_t)blockIdx.x * blockDim.x + threadIdx.x;
    if (offset < count && check(&J, table, start + offset))
        atomicCAS(found, ~0ULL, (unsigned long long)(start + offset));
}
static void cuda_ok(cudaError_t e) {
    if (e != cudaSuccess) { fprintf(stderr, "CUDA: %s\n", cudaGetErrorString(e)); exit(1); }
}
#endif

// ---------- ฝั่ง host ----------
static int hexval(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    c = (char)tolower((unsigned char)c);
    return (c >= 'a' && c <= 'f') ? c - 'a' + 10 : -1;
}
static const char *read_line(const char *prompt, char *buf, int n) {
    printf("%s", prompt); fflush(stdout);
    if (!fgets(buf, n, stdin)) exit(1);
    buf[strcspn(buf, "\r\n ")] = 0;
    return (buf[0] == '0' && (buf[1] == 'x' || buf[1] == 'X')) ? buf + 2 : buf;
}
static double elapsed_seconds(std::chrono::steady_clock::time_point start) {
    return std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
}
static void format_duration(double seconds, char *out, size_t size) {
    if (seconds < 0) seconds = 0;
    uint64_t total = (uint64_t)(seconds + 0.5);
    uint64_t days = total / 86400;
    if (days >= 1000) {
        static const char *suffix[] = {"k", "M", "G", "T"};
        double scaled_days = (double)days;
        int unit = -1;
        do {
            scaled_days /= 1000.0;
            unit++;
        } while (scaled_days >= 1000.0 && unit < 3);
        snprintf(out, size, "%.2f%s d", scaled_days, suffix[unit]);
        return;
    }
    uint64_t hours = (total / 3600) % 24;
    uint64_t minutes = (total / 60) % 60;
    uint64_t secs = total % 60;
    if (days)
        snprintf(out, size, "%llud %02llu:%02llu:%02llu",
                 (unsigned long long)days, (unsigned long long)hours,
                 (unsigned long long)minutes, (unsigned long long)secs);
    else
        snprintf(out, size, "%02llu:%02llu:%02llu",
                 (unsigned long long)(total / 3600),
                 (unsigned long long)minutes, (unsigned long long)secs);
}
static void format_count(uint64_t value, char *out, size_t size) {
    static const char *suffix[] = {"k", "M", "G", "T"};
    double scaled = (double)value;
    int unit = -1;
    while (scaled >= 1000.0 && unit < 3) {
        scaled /= 1000.0;
        unit++;
    }
    if (unit < 0)
        snprintf(out, size, "%llu", (unsigned long long)value);
    else
        snprintf(out, size, "%.2f%s", scaled, suffix[unit]);
}
static void build_table(affine *table) {           // table[j*16+d] = d * 16^j * G
    affine B = {
        {{0x16F81798,0x59F2815B,0x2DCE28D9,0x029BFCDB,0xCE870B07,0x55A06295,0xF9DCBBAC,0x79BE667E}},
        {{0xFB10D4B8,0x9C47D08F,0xA6855419,0xFD17B448,0x0E1108A8,0x5DA4FBFC,0x26A3C465,0x483ADA77}}};
    for (int j = 0; j < 64; j++) {
        jac p; p.inf = 1;
        for (int d = 1; d < 16; d++) { p = jadd(p, B); table[j * 16 + d] = to_affine(p); }
        p = jadd(p, B);
        B = to_affine(p);
    }
}

static void print_usage(const char *program) {
    printf("Usage: %s [-H PRIVATE_KEY] [-a ETH_ADDRESS] [--help]\n", program);
    puts("  -H PRIVATE_KEY  Key template; use ? for one unknown hex digit or a trailing * for the remaining suffix.");
    puts("  -a ETH_ADDRESS  Ethereum address (40 hex digits, optional 0x prefix).");
    puts("  --help          Show this help message.");
    puts("Any input not supplied as an option is entered interactively.");
}

int main(int argc, char **argv) {
    static affine table[64 * 16];
    char kbuf[128], abuf[128];
    const char *key_arg = NULL;
    const char *address_arg = NULL;
    int gui_mode = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            print_usage(argv[0]);
            return 0;
        } else if (strcmp(argv[i], "--gui") == 0) {
            gui_mode = 1;
        } else if (strcmp(argv[i], "-H") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "Option -H requires a private key template.\n");
                print_usage(argv[0]);
                return 2;
            }
            if (key_arg) {
                fprintf(stderr, "Option -H may be specified only once.\n");
                return 2;
            }
            key_arg = argv[++i];
        } else if (strcmp(argv[i], "-a") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "Option -a requires an Ethereum address.\n");
                print_usage(argv[0]);
                return 2;
            }
            if (address_arg) {
                fprintf(stderr, "Option -a may be specified only once.\n");
                return 2;
            }
            address_arg = argv[++i];
        } else {
            fprintf(stderr, "Unknown option: %s\n", argv[i]);
            print_usage(argv[0]);
            return 2;
        }
    }

    char *key;
    if (key_arg) {
        size_t arg_len = strlen(key_arg);
        if (arg_len >= sizeof kbuf) {
            puts("คีย์ยาวเกินไป");
            return 1;
        }
        memcpy(kbuf, key_arg, arg_len + 1);
        key = kbuf;
    } else {
        key = (char *)read_line("private key (ใช้ ? หรือ * ท้ายคีย์): ", kbuf, sizeof kbuf);
    }
    const char *adr;
    if (address_arg) {
        size_t arg_len = strlen(address_arg);
        if (arg_len >= sizeof abuf) {
            puts("แอดเดรสยาวเกินไป");
            return 1;
        }
        memcpy(abuf, address_arg, arg_len + 1);
        adr = (abuf[0] == '0' && (abuf[1] == 'x' || abuf[1] == 'X')) ? abuf + 2 : abuf;
    } else {
        adr = read_line("แอดเดรสของคุณ: ", abuf, sizeof abuf);
    }
    size_t key_len = strlen(key);
    if (key_len && key[key_len - 1] == '*') {
        size_t prefix_len = key_len - 1;
        if (prefix_len >= 64) { puts("รูปแบบคีย์ไม่ถูกต้อง"); return 1; }
        memset(key + prefix_len, '?', 64 - prefix_len);
        key[64] = '\0';
    }
    if (strlen(key) != 64 || strlen(adr) != 40) { puts("ความยาวไม่ถูกต้อง"); return 1; }
    int missing_digits = 0;
    for (int i = 0; i < 64; i++) if (key[i] == '?') missing_digits++;
    if (missing_digits > 15) {
        fprintf(stderr,
                "คีย์มีตัวที่หาย %d ตัว (ต้องลอง 16^%d แบบ); รองรับสูงสุด 15 ตัว\n",
                missing_digits, missing_digits);
        return 1;
    }

#ifdef __CUDACC__
    int device_count = 0;
    cudaError_t device_status = cudaGetDeviceCount(&device_count);
    if (device_status != cudaSuccess || device_count == 0) {
        fprintf(stderr, "Backend: CUDA requested, but no usable NVIDIA GPU was found");
        if (device_status != cudaSuccess)
            fprintf(stderr, " (%s)", cudaGetErrorString(device_status));
        fputc('\n', stderr);
        return 1;
    }
    int device_id = 0;
    cuda_ok(cudaGetDevice(&device_id));
    cudaDeviceProp device_props;
    cuda_ok(cudaGetDeviceProperties(&device_props, device_id));
    printf("Backend: %s (device %d, compute capability %d.%d)\n",
           device_props.name, device_id, device_props.major, device_props.minor);
    if (gui_mode)
        fprintf(stderr, "@GUI|DEVICE|%s (device %d, compute capability %d.%d)\n",
                device_props.name, device_id, device_props.major, device_props.minor);
#else
    puts("Backend: CPU (built without CUDA)");
    if (gui_mode) fprintf(stderr, "@GUI|DEVICE|CPU (built without CUDA)\n");
#endif

    job J; memset(&J, 0, sizeof J); J.base.inf = 1;
    for (int i = 0; i < 20; i++) {
        int h = hexval(adr[2 * i]), l = hexval(adr[2 * i + 1]);
        if (h < 0 || l < 0) { puts("แอดเดรสไม่ถูกต้อง"); return 1; }
        J.target[i] = (uint8_t)(h * 16 + l);
    }
    build_table(table);
    for (int i = 0; i < 64; i++) {
        int j = 63 - i;                            // ตำแหน่ง nibble นับจากหลักต่ำสุด
        if (key[i] == '?') {
            J.pos[J.holes++] = j;
        } else {
            int d = hexval(key[i]);
            if (d < 0) { puts("คีย์ไม่ถูกต้อง"); return 1; }
            if (d) J.base = jadd(J.base, table[j * 16 + d]);
        }
    }
    uint64_t total = 1ULL << (4 * J.holes), hit = UINT64_MAX;
    char total_text[40];
    format_count(total, total_text, sizeof total_text);
    printf("ต้องลองสูงสุด %s แบบ (%llu)\n", total_text, (unsigned long long)total);
    if (gui_mode)
        fprintf(stderr, "@GUI|TOTAL|%s|%llu\n", total_text, (unsigned long long)total);
    const std::chrono::steady_clock::time_point search_start = std::chrono::steady_clock::now();

#ifdef __CUDACC__
    affine *dtable; unsigned long long *dfound, found = ~0ULL;
    cuda_ok(cudaMalloc(&dtable, sizeof table));
    cuda_ok(cudaMalloc(&dfound, sizeof found));
    cuda_ok(cudaMemcpy(dtable, table, sizeof table, cudaMemcpyHostToDevice));
    cuda_ok(cudaMemcpy(dfound, &found, sizeof found, cudaMemcpyHostToDevice));
    for (uint64_t start = 0; start < total && found == ~0ULL;) {
        uint64_t count = total - start;
        if (count > BATCH) count = BATCH;
        unsigned int blocks = (unsigned int)((count + BLOCK - 1) / BLOCK);
        search<<<blocks, BLOCK>>>(J, dtable, start, count, dfound);
        cuda_ok(cudaGetLastError());
        cuda_ok(cudaMemcpy(&found, dfound, sizeof found, cudaMemcpyDeviceToHost));
        start += count;
        if (found == ~0ULL) {
            double elapsed = elapsed_seconds(search_start);
            char eta[40];
            double remaining = start ? elapsed * (double)(total - start) / (double)start : 0;
            format_duration(remaining, eta, sizeof eta);
            char elapsed_text[40];
            format_duration(elapsed, elapsed_text, sizeof elapsed_text);
            char rate_text[48];
            format_count(elapsed > 0 ? (uint64_t)((double)start / elapsed) : 0,
                         rate_text, sizeof rate_text);
            strcat(rate_text, " keys/s");
            printf("\rลองแล้ว %.2f%% | ใช้เวลา %s | เหลือประมาณ %s",
                   100.0 * (double)start / (double)total, elapsed_text, eta);
            fflush(stdout);
            if (gui_mode) {
                fprintf(stderr, "@GUI|PROGRESS|%s|%s|%s\n", elapsed_text, eta, rate_text);
                fflush(stderr);
            }
        }
    }
    hit = found;
#else
    for (uint64_t i = 0; i < total; i++) {
        if (check(&J, table, i)) { hit = i; break; }
        if ((i & ((1ULL << 20) - 1)) == ((1ULL << 20) - 1) && i + 1 < total) {
            double elapsed = elapsed_seconds(search_start);
            char elapsed_text[40], eta[40];
            uint64_t done = i + 1;
            format_duration(elapsed, elapsed_text, sizeof elapsed_text);
            format_duration(elapsed * (double)(total - done) / (double)done, eta, sizeof eta);
            char rate_text[48];
            format_count(elapsed > 0 ? (uint64_t)((double)done / elapsed) : 0,
                         rate_text, sizeof rate_text);
            strcat(rate_text, " keys/s");
            printf("\rTried %.2f%% | elapsed %s | ETA %s",
                   100.0 * (double)done / (double)total, elapsed_text, eta);
            fflush(stdout);
            if (gui_mode) {
                fprintf(stderr, "@GUI|PROGRESS|%s|%s|%s\n", elapsed_text, eta, rate_text);
                fflush(stderr);
            }
        }
    }
#endif

    char elapsed_text[40];
    format_duration(elapsed_seconds(search_start), elapsed_text, sizeof elapsed_text);
    printf("\nSearch time: %s\n", elapsed_text);
    if (gui_mode) fprintf(stderr, "@GUI|ELAPSED|%s\n", elapsed_text);
    if (hit == UINT64_MAX) {
        puts("ไม่พบ ตรวจตำแหน่ง ? และแอดเดรสอีกครั้ง");
        if (gui_mode) fprintf(stderr, "@GUI|RESULT|NOT_FOUND\n");
        return 1;
    }
    char out[65]; strcpy(out, key);
    for (int i = 0, h = 0; i < 64; i++)
        if (key[i] == '?') out[i] = "0123456789abcdef"[(hit >> (4 * h++)) & 15];
    printf("\nพบแล้ว: %s\n", out);
    if (gui_mode) fprintf(stderr, "@GUI|RESULT|%s\n", out);
    return 0;
}
