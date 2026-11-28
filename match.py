#!/usr/bin/env python3
"""match.py <engA> <engB> <games> <movetime_ms> [seed] -- A vs B, colours swapped, random 6-ply openings.
Prints running score and final Elo estimate (A relative to B)."""
import chess, chess.engine, random, sys, math, time
a_path, b_path = sys.argv[1], sys.argv[2]
games = int(sys.argv[3]); mt = int(sys.argv[4]) / 1000.0
seed = int(sys.argv[5]) if len(sys.argv) > 5 else 1
rng = random.Random(seed)
def opening():
    while True:
        b = chess.Board()
        for _ in range(6):
            mv = rng.choice(list(b.legal_moves)); b.push(mv)
        if not b.is_game_over(): return b
def play(white, black, start):
    b = start.copy(stack=False); eng = {chess.WHITE: white, chess.BLACK: black}
    while not b.is_game_over(claim_draw=True) and b.ply() < 400:
        r = eng[b.turn].play(b, chess.engine.Limit(time=mt))
        if r.move is None or r.move not in b.legal_moves: return ("illegal", b.turn)
        b.push(r.move)
    res = b.result(claim_draw=True)
    return (res, None)
A = chess.engine.SimpleEngine.popen_uci(a_path); B = chess.engine.SimpleEngine.popen_uci(b_path)
w = d = l = 0; t0 = time.time()
for g in range(games // 2):
    start = opening()
    for flip in (0, 1):
        A.protocol.send_line("ucinewgame") if False else None
        wh, bl = (A, B) if flip == 0 else (B, A)
        res, bad = play(wh, bl, start)
        if res == "illegal":
            a_bad = (bad == chess.WHITE) == (flip == 0); print("ILLEGAL MOVE by", "A" if a_bad else "B")
            if a_bad: l += 1
            else: w += 1
            continue
        s = {"1-0": 1, "0-1": 0, "1/2-1/2": 0.5, "*": 0.5}[res]
        if flip == 1: s = 1 - s
        if s == 1: w += 1
        elif s == 0: l += 1
        else: d += 1
    n = w + d + l
    sc = (w + d / 2) / n
    elo = -400 * math.log10(1 / max(min(sc, 0.999), 0.001) - 1)
    print(f"games {n}: +{w}, ={d}, -{l}  score {sc:.3f}  elo {elo:+.0f}  ({time.time()-t0:.0f}s)", flush=True)
A.quit(); B.quit()
