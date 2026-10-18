"""rng: ISAAC64 generates its next batch one value per draw instead of all 256 at once when the batch runs out. The batch loop is
bound by its own dependency chain (each b needs a load indexed by the previous y: ~9 cycles per value, 4.4% of step cycles);
one step per draw puts that chain between hundreds of game instructions. Same algorithm, same order of state updates, so every
context yields the same sequence; only init (which rebuilds the state) and next_uint64 touch it, and struct copies (lgen swaps)
carry the in-progress batch along. The step's mix is selected by masks, not a switch (a 4-way branch between draws would miss)."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, old, new):
    p = s / rel; t = p.read_text(); assert t.count(old) == 1, (rel, old[:60]); p.write_text(t.replace(old, new))
edit('include/isaac64.h', '''  uint64_t a;
  uint64_t b;
  uint64_t c;
};''', '''  uint64_t a;
  uint64_t b;
  uint64_t c;
  uint64_t q[ISAAC64_SZ]; /* rng: the next batch, filled one value per draw */
  unsigned k;             /* rng: values of q generated so far */
};''')
edit('src/isaac64.c', '''    memcpy(m+i,x,sizeof(x));
  }
  isaac64_update(_ctx);
}

uint64_t isaac64_next_uint64(isaac64_ctx *_ctx){
  if(!_ctx->n)isaac64_update(_ctx);
  return _ctx->r[--_ctx->n];
}''', '''    memcpy(m+i,x,sizeof(x));
  }
  isaac64_update(_ctx);
  _ctx->k=0;
  _ctx->b+=++_ctx->c; /* rng: the next batch starts now */
}

uint64_t isaac64_next_uint64(isaac64_ctx *_ctx){
  static const unsigned char SL[4]={21,0,12,0},SR[4]={0,5,0,33};
  static const uint64_t LM[4]={ISAAC64_MASK,0,ISAAC64_MASK,0},RM[4]={0,ISAAC64_MASK,0,ISAAC64_MASK},CP[4]={ISAAC64_MASK,0,0,0};
  uint64_t *m=_ctx->m;
  uint64_t a,x,y;
  unsigned i,j;
  if(!_ctx->n){ /* the next batch is complete */
    memcpy(_ctx->r,_ctx->q,sizeof(_ctx->r));
    _ctx->n=ISAAC64_SZ;
    _ctx->k=0;
    _ctx->b+=++_ctx->c;
  }
  i=_ctx->k++;
  j=i&3;
  a=_ctx->a;
  x=m[i];
  a=((a^((a<<SL[j])&LM[j])^((a>>SR[j])&RM[j]))^CP[j])+m[(i+ISAAC64_SZ/2)&(ISAAC64_SZ-1)];
  m[i]=y=m[lower_bits(x)]+a+_ctx->b;
  _ctx->q[i]=_ctx->b=m[upper_bits(y)]+x;
  _ctx->a=a;
  return _ctx->r[--_ctx->n];
}''')
print('rng applied')
