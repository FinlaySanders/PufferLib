/* S1a kernel trace: one record per fast move, captured around the movement window and the selection (NH_MT2_KTRACE builds only) */
#ifndef NH_KTRACE_H
#define NH_KTRACE_H
#define NH_KT_MAXDRAW 16
enum { KT_PEACEFUL = 1, KT_SHORTSIGHTED = 2, KT_COULDSEE = 4, KT_TEMPLE = 8, KT_SOKOBAN = 16, KT_ROGUE = 32, KT_CANOPEN = 64,
       KT_DOORBUSTER = 128, KT_AMORPHOUS = 256, KT_NODIAG = 512, KT_CANUNLOCK = 1024, KT_CANTSQUEEZE = 2048, KT_S7 = 4096 };
struct nh_kt_rec {
    unsigned char omx, omy, gx, gy, ux, uy, mux, muy;
    signed char appr, plain, cnt, chi;
    unsigned char nix, niy, mmoved, ndraws;
    unsigned short kflags;
    unsigned char wc, serial;        /* worm_cross for diagonal bits 0,2,6,8 -> bits 0..3; env serial (low byte) */
    unsigned int col[3][4];          /* columns omx-1..omx+1: nonrock, occupied, bad, door */
    unsigned int ospecial, ogas;     /* origin column special, gas */
    unsigned char rmf[9];            /* rmflags of the nine window cells, window-bit order */
    unsigned char mtrack[8];         /* x0 y0 .. x3 y3 */
    unsigned char pad[3];
    unsigned short drawn[NH_KT_MAXDRAW], drawr[NH_KT_MAXDRAW];
};
#endif
