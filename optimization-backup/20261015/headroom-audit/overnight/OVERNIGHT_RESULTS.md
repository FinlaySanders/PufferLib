# Overnight results (generated)

## Exactness and builds

- [23:51:30] B e1 exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_e1 16777216 0] 8-game obs=948bc4a0d1ab2b7b
- [00:04:55] B v3hard exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_v3hard 16777216 0] 8-game obs=948bc4a0d1ab2b7b
- [00:18:19] B e6 exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_e6 16777216 0] 8-game obs=948bc4a0d1ab2b7b
- [00:31:52] B native exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_native 16777216 0] 8-game obs=948bc4a0d1ab2b7b
- [00:45:23] B hard exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_hard 16777216 0] 8-game obs=948bc4a0d1ab2b7b
- [00:58:46] B v3e1e6 exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_v3e1e6 16777216 0] 8-game obs=948bc4a0d1ab2b7b

## Experiments vs the v2.3f PGO base (rot16, 128 games)

| experiment | P-core base | P-core exp | P gain | E-core base | E-core exp | E gain | obs hashes |
|---|---:|---:|---:|---:|---:|---:|---|
| e1 | 42,376 | 42,710 | +0.79% | 28,550 | 28,730 | +0.63% | 7a111519e889cf75 |
| v3hard | 42,325 | 43,241 | +2.16% | 28,590 | 29,263 | +2.36% | 7a111519e889cf75 |
| e6 | 42,389 | 42,413 | +0.06% | 28,615 | 28,528 | -0.30% | 7a111519e889cf75 |
| native | 42,365 | 43,137 | +1.82% | 28,614 | 28,966 | +1.23% | 7a111519e889cf75 |
| hard | 42,375 | 42,789 | +0.98% | 28,579 | 28,859 | +0.98% | 7a111519e889cf75 |
| v3e1e6 | 42,382 | 43,724 | +3.17% | 28,580 | 29,160 | +2.03% | 7a111519e889cf75 |

## Packer PA+PC (harness header): A 44,579 vs C 44,726 = +0.33%  (reps A [44553.84, 44594.49, 44589.08], C [44719.47, 44746.32, 44713.18])

## Rotation sweep (games in the active set per core; base engine, P-core)

- ROT A=1  sps=51254.34 obs=7a111519e889cf75 
- ROT A=2  sps=49195.43 obs=7a111519e889cf75 
- ROT A=4  sps=46917.71 obs=7a111519e889cf75 
- ROT A=8  sps=44517.13 obs=7a111519e889cf75 
- ROT A=16  sps=42326.88 obs=7a111519e889cf75 
- ROT A=32  sps=40271.32 obs=7a111519e889cf75 
- ROT A=64  sps=39549.97 obs=7a111519e889cf75 

## Whole-box scaling by core set (hybrid harness, zero latency)

- SCALE base W8 cores[0,2,4,6,8,10,12,14]  sps=385428.32 obs=b97835c62aaf388f 
- SCALE base W16 cores[16-31]  sps=505281.68 obs=b97835c62aaf388f 
- SCALE base W24 cores[-]  sps=799351.59 obs=b97835c62aaf388f 
- SCALE base W32 cores[-]  sps=838498.69 obs=b97835c62aaf388f 
- SCALE v3hard W8 cores[0,2,4,6,8,10,12,14]  sps=391082.86 obs=b97835c62aaf388f 
- SCALE v3hard W16 cores[16-31]  sps=519387.53 obs=b97835c62aaf388f 
- SCALE v3hard W24 cores[-]  sps=811770.13 obs=b97835c62aaf388f 
- SCALE v3hard W32 cores[-]  sps=856243.77 obs=b97835c62aaf388f 

## Whole-box scoreboard (24 workers, zero latency, 4 reps)

- base: mean 790,308 (reps 789,636, 793,907, 788,926, 788,765)
- x3: mean 812,250 (reps 815,884, 809,474, 810,930, 812,711), +2.78% vs base
- v3hard: mean 812,720 (reps 817,418, 817,137, 810,603, 805,721), +2.84% vs base
- v3e1e6: mean 814,628 (reps 811,128, 819,458, 809,758, 818,168), +3.08% vs base

## Log

    [23:34:53] overnight start; base d3ec2398 twin c6063b6a
    [23:36:54] A pmem (record on cpu 2):  sps=42058.67
    [23:38:55] A ptd3 (stat on cpu 2):  sps=42018.36
    [23:40:56] A ptd4 (stat on cpu 2):  sps=41938.67
    [23:43:56] A ecore (record on cpu 16):  sps=28239.82
    [23:46:56] A etd (stat on cpu 16):  sps=28390.72
    [23:49:55] A emem (record on cpu 16):  sps=28321.53
    [23:50:37] B e1 built [] PGO READY ov_e1 82c743561c46f784627cc06c
    [23:51:30] B e1 exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_e1 16777216 0] 8-game obs=948bc4a0d1ab2b7b
    [00:03:26] B e1 A/B done
    [00:04:08] B v3hard built [-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection] PGO READY ov_v3hard ee6d64549a8de064eb2b
    [00:04:55] B v3hard exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_v3hard 16777216 0] 8-game obs=948bc4a0d1ab2b7b
    [00:16:46] B v3hard A/B done
    [00:17:27] B e6 built [] PGO READY ov_e6 d250a79bc1bdfeee8a119ed7
    [00:18:19] B e6 exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_e6 16777216 0] 8-game obs=948bc4a0d1ab2b7b
    [00:30:17] B e6 A/B done
    [00:30:59] B native built [-march=native] PGO READY ov_native 001cc1f71bfc48abbeb4
    [00:31:52] B native exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_native 16777216 0] 8-game obs=948bc4a0d1ab2b7b
    [00:43:45] B native A/B done
    [00:44:26] B hard built [-fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection] PGO READY ov_hard 04e8db4f8cd7bc54f3bff6
    [00:45:23] B hard exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_hard 16777216 0] 8-game obs=948bc4a0d1ab2b7b
    [00:57:18] B hard A/B done
    [00:58:00] B v3e1e6 built [-march=x86-64-v3 -fno-stack-protector -fcf-protection=none -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -fno-stack-clash-protection] PGO READY ov_v3e1e6 f95710bdd76f301812cd
    [00:58:46] B v3e1e6 exactness: gates rc=0 passes=5 corpus [HASHES lines_ov_v3e1e6 16777216 0] 8-game obs=948bc4a0d1ab2b7b
    [01:10:35] B v3e1e6 A/B done
    [01:16:18] packer A/B done
    [01:18:53] C1 atlas done: ==514158== Collected : 11869019512 3048103466 944457145 114652569 37823565 9772615 12848 154427 71330 1855672259 1228581
    [01:19:08] C2 window warm 0 steps 512 done
    [01:20:12] C2 window warm 512 steps 1536 done
    [01:22:11] C2 window warm 2048 steps 2048 done
    [01:23:37] C2 window warm 8192 steps 512 done
    [01:30:18] C3 rotation sweep done
    [01:34:48] C4 scaling done
    [01:34:49] C5 trace: 1599527 bytes
    [01:36:44] C6 census done
    [01:43:08] D scoreboard done
    [01:43:08] OVERNIGHT_DONE
    [01:45:36] E1 packer callgrind done
    [01:49:58] E2 pool bound done
POOL base rt0 rep1  sps=578233.42 obs=b97835c62aaf388f 
POOL base rt350 rep1  sps=497208.69 obs=b97835c62aaf388f 
POOL v3e1e6 rt0 rep1  sps=597265.59 obs=b97835c62aaf388f 
POOL v3e1e6 rt350 rep1  sps=509831.26 obs=b97835c62aaf388f 
POOL base rt0 rep2  sps=565955.56 obs=b97835c62aaf388f 
POOL base rt350 rep2  sps=506970.46 obs=b97835c62aaf388f 
POOL v3e1e6 rt0 rep2  sps=581317.09 obs=b97835c62aaf388f 
POOL v3e1e6 rt350 rep2  sps=514135.11 obs=b97835c62aaf388f 

## Hardware counters per agent step (P-core, 2 pairs each; base = v2.3f PGO)

### e1
```
r1 cycles                         134558.0 ->   133468.1 per step  -0.81%
r1 instructions                   322651.6 ->   324909.1 per step  +0.70%
r1 branch-misses                    1327.8 ->     1283.9 per step  -3.31%
r1 L1-dcache-load-misses            1221.3 ->     1226.8 per step  +0.46%
r1 mem_load_retired.l2_miss           58.8 ->       57.5 per step  -2.17%
r1 frontend_retired.dsb_miss        9313.6 ->     8658.7 per step  -7.03%
r1 frontend_retired.l1i_miss        1181.2 ->     1127.9 per step  -4.51%
r2 cycles                         134597.4 ->   133508.3 per step  -0.81%
r2 instructions                   322600.2 ->   324960.6 per step  +0.73%
r2 branch-misses                    1327.3 ->     1284.3 per step  -3.24%
r2 L1-dcache-load-misses            1221.5 ->     1227.9 per step  +0.52%
r2 mem_load_retired.l2_miss           60.8 ->       57.8 per step  -4.89%
r2 frontend_retired.dsb_miss        9309.8 ->     8664.1 per step  -6.94%
r2 frontend_retired.l1i_miss        1183.5 ->     1131.1 per step  -4.43%
```

### e6
```
r1 cycles                         134592.1 ->   134352.4 per step  -0.18%
r1 instructions                   322699.6 ->   321957.6 per step  -0.23%
r1 branch-misses                    1327.2 ->     1360.1 per step  +2.48%
r1 L1-dcache-load-misses            1222.8 ->     1224.2 per step  +0.12%
r1 mem_load_retired.l2_miss           59.7 ->       58.0 per step  -2.77%
r1 frontend_retired.dsb_miss        9338.6 ->     9095.0 per step  -2.61%
r1 frontend_retired.l1i_miss        1187.2 ->     1188.4 per step  +0.11%
r2 cycles                         134512.0 ->   134405.0 per step  -0.08%
r2 instructions                   323047.1 ->   322392.9 per step  -0.20%
r2 branch-misses                    1325.6 ->     1358.9 per step  +2.51%
r2 L1-dcache-load-misses            1220.0 ->     1222.3 per step  +0.19%
r2 mem_load_retired.l2_miss           62.5 ->       59.7 per step  -4.40%
r2 frontend_retired.dsb_miss        9276.4 ->     9090.2 per step  -2.01%
r2 frontend_retired.l1i_miss        1180.1 ->     1186.4 per step  +0.53%
```

### hard
```
r1 cycles                         134512.9 ->   133244.8 per step  -0.94%
r1 instructions                   322626.0 ->   319886.9 per step  -0.85%
r1 branch-misses                    1327.0 ->     1321.7 per step  -0.40%
r1 L1-dcache-load-misses            1222.8 ->     1205.9 per step  -1.38%
r1 mem_load_retired.l2_miss           58.9 ->       57.6 per step  -2.14%
r1 frontend_retired.dsb_miss        9325.1 ->     9049.1 per step  -2.96%
r1 frontend_retired.l1i_miss        1188.3 ->     1198.8 per step  +0.88%
r2 cycles                         134527.2 ->   133250.8 per step  -0.95%
r2 instructions                   323208.9 ->   319804.8 per step  -1.05%
r2 branch-misses                    1324.4 ->     1323.5 per step  -0.07%
r2 L1-dcache-load-misses            1219.5 ->     1209.7 per step  -0.80%
r2 mem_load_retired.l2_miss           60.7 ->       53.4 per step -12.10%
r2 frontend_retired.dsb_miss        9270.4 ->     9061.4 per step  -2.25%
r2 frontend_retired.l1i_miss        1181.0 ->     1202.9 per step  +1.85%
```

### v3hard
```
r1 cycles                         134557.2 ->   131679.1 per step  -2.14%
r1 instructions                   323108.8 ->   313321.6 per step  -3.03%
r1 branch-misses                    1327.4 ->     1330.7 per step  +0.25%
r1 L1-dcache-load-misses            1221.3 ->     1210.6 per step  -0.88%
r1 mem_load_retired.l2_miss           58.7 ->       57.8 per step  -1.44%
r1 frontend_retired.dsb_miss        9299.2 ->     8890.8 per step  -4.39%
r1 frontend_retired.l1i_miss        1183.1 ->     1139.6 per step  -3.67%
r2 cycles                         134500.0 ->   131695.9 per step  -2.08%
r2 instructions                   323185.2 ->   313300.0 per step  -3.06%
r2 branch-misses                    1325.5 ->     1331.8 per step  +0.48%
r2 L1-dcache-load-misses            1221.5 ->     1212.2 per step  -0.77%
r2 mem_load_retired.l2_miss           58.5 ->       53.8 per step  -8.09%
r2 frontend_retired.dsb_miss        9279.4 ->     8896.8 per step  -4.12%
r2 frontend_retired.l1i_miss        1180.4 ->     1136.0 per step  -3.77%
```

### native
```
r1 cycles                         134558.2 ->   132077.4 per step  -1.84%
r1 instructions                   323395.2 ->   316996.9 per step  -1.98%
r1 branch-misses                    1325.0 ->     1333.5 per step  +0.64%
r1 L1-dcache-load-misses            1218.7 ->     1223.2 per step  +0.37%
r1 mem_load_retired.l2_miss           61.3 ->       57.7 per step  -5.90%
r1 frontend_retired.dsb_miss        9270.6 ->     9294.1 per step  +0.25%
r1 frontend_retired.l1i_miss        1177.4 ->     1244.2 per step  +5.68%
r2 cycles                         134494.1 ->   132282.2 per step  -1.64%
r2 instructions                   322680.1 ->   317265.5 per step  -1.68%
r2 branch-misses                    1326.8 ->     1335.0 per step  +0.61%
r2 L1-dcache-load-misses            1221.2 ->     1223.3 per step  +0.17%
r2 mem_load_retired.l2_miss           58.9 ->       59.8 per step  +1.67%
r2 frontend_retired.dsb_miss        9325.5 ->     9257.5 per step  -0.73%
r2 frontend_retired.l1i_miss        1184.1 ->     1237.6 per step  +4.52%
```

### v3e1e6
```
r1 cycles                         134537.7 ->   130379.4 per step  -3.09%
r1 instructions                   322962.1 ->   313375.2 per step  -2.97%
r1 branch-misses                    1327.5 ->     1284.8 per step  -3.22%
r1 L1-dcache-load-misses            1220.7 ->     1211.9 per step  -0.72%
r1 mem_load_retired.l2_miss           59.0 ->       58.2 per step  -1.36%
r1 frontend_retired.dsb_miss        9298.1 ->     8592.5 per step  -7.59%
r1 frontend_retired.l1i_miss        1183.8 ->     1115.7 per step  -5.76%
r2 cycles                         134666.3 ->   130378.2 per step  -3.18%
r2 instructions                   322704.9 ->   313465.0 per step  -2.86%
r2 branch-misses                    1328.2 ->     1282.4 per step  -3.45%
r2 L1-dcache-load-misses            1222.7 ->     1212.9 per step  -0.80%
r2 mem_load_retired.l2_miss           61.3 ->       58.2 per step  -5.04%
r2 frontend_retired.dsb_miss        9329.7 ->     8540.6 per step  -8.46%
r2 frontend_retired.l1i_miss        1184.2 ->     1111.4 per step  -6.15%
```

### x3
```
r1 cycles                         134546.3 ->   131725.5 per step  -2.10%
r1 instructions                   323120.0 ->   316511.0 per step  -2.05%
r1 branch-misses                    1325.4 ->     1332.5 per step  +0.54%
r1 L1-dcache-load-misses            1219.7 ->     1215.0 per step  -0.38%
r1 mem_load_retired.l2_miss           59.9 ->       58.4 per step  -2.42%
r1 frontend_retired.dsb_miss        9296.3 ->     8982.4 per step  -3.38%
r1 frontend_retired.l1i_miss        1182.1 ->     1171.4 per step  -0.91%
r2 cycles                         134488.2 ->   131749.0 per step  -2.04%
r2 instructions                   323380.9 ->   316545.4 per step  -2.11%
r2 branch-misses                    1325.3 ->     1333.6 per step  +0.63%
r2 L1-dcache-load-misses            1218.8 ->     1216.3 per step  -0.21%
r2 mem_load_retired.l2_miss           59.1 ->       54.9 per step  -7.05%
r2 frontend_retired.dsb_miss        9274.6 ->     8997.4 per step  -2.99%
r2 frontend_retired.l1i_miss        1180.6 ->     1169.9 per step  -0.91%
```
