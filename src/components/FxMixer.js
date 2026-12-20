import { useCallback, useEffect, useRef, useState } from 'react';
import { ALL_LOOPERS, CMD, VOL_UNITY, dbLabel, eqArg, filterArg, gainArg, machineArg, volGain, volPos } from '../lib/protocol';
import HoldButton from './HoldButton';

// The mixer: one strip per instrument + "Generale". Two pages with the same strips:
//  - Filtri: the DJ filter as a vertical fader (up = alto / passa-alto, down = basso /
//    passa-basso, middle = aperto) and the kill of the three bands. Generale = the master
//    FX on top of the tracks. The FX of one section stay in the old panel ("Sezioni").
//  - Volumi: REAPER's track faders (the whole instrument), Generale = the master, plus
//    the drum machine tracks. 0 dB at the notch.

const THROTTLE_MS = 50;
const BANDS = [
  { key: 'lo', label: 'B', name: 'Bassi' },
  { key: 'mid', label: 'M', name: 'Medi' },
  { key: 'hi', label: 'A', name: 'Alti' },
];
const MODE_KEY = 'mylooper.mixer.mode';
const readMode = () => {
  try {
    return window.localStorage.getItem(MODE_KEY) === 'vol' ? 'vol' : 'fx';
  } catch {
    return 'fx';
  }
};

// one throttle per knob, so two faders moved together both arrive
function useKnobSender(send) {
  const k = useRef({});
  return useCallback(
    (key, target, code, arg) => {
      const x = (k.current[key] ||= { last: 0, timer: null, p: null });
      x.p = [target, code, arg];
      const flush = () => {
        x.last = performance.now();
        x.timer = null;
        if (x.p) send(x.p[0], x.p[1], x.p[2]);
      };
      const wait = THROTTLE_MS - (performance.now() - x.last);
      if (wait <= 0) flush();
      else if (!x.timer) x.timer = setTimeout(flush, wait);
    },
    [send]
  );
}

export const filLabel = (f) =>
  f < -0.02 ? `Basso ${Math.round(-f * 100)}%` : f > 0.02 ? `Alto ${Math.round(f * 100)}%` : 'Aperto';

// vertical fader, relative drag (it never jumps where you touch), double tap = home.
//   filter: -1..1, home 0 in the middle, fill from the middle
//   volume:  0..1, home VOL_UNITY (0 dB), fill from the bottom
function Fader({ value, onChange, label, vol }) {
  const ref = useRef(null);
  const drag = useRef(null);
  const lastTap = useRef(0);
  const [local, setLocal] = useState(null);
  const hold = useRef(null);
  const v = local ?? value;
  const min = vol ? 0 : -1;
  const home = vol ? VOL_UNITY : 0;
  useEffect(() => () => clearTimeout(hold.current), []);

  const set = (nv) => {
    nv = Math.max(min, Math.min(1, nv));
    if (Math.abs(nv - home) < (vol ? 0.015 : 0.04)) nv = home; // a notch: easy to find
    setLocal(nv);
    onChange(nv);
  };
  const release = () => {
    clearTimeout(hold.current);
    hold.current = setTimeout(() => setLocal(null), 700); // until REAPER sends it back
  };
  const down = (e) => {
    e.preventDefault();
    const now = performance.now();
    if (now - lastTap.current < 320) {
      lastTap.current = 0;
      set(home);
      release();
      return;
    }
    lastTap.current = now;
    e.currentTarget.setPointerCapture?.(e.pointerId);
    clearTimeout(hold.current);
    drag.current = { id: e.pointerId, y0: e.clientY, v0: v };
  };
  const move = (e) => {
    const d = drag.current;
    if (!d || d.id !== e.pointerId) return;
    const h = ref.current ? ref.current.clientHeight : 300;
    if (Math.abs(e.clientY - d.y0) > 4) lastTap.current = 0;
    set(d.v0 - ((e.clientY - d.y0) / h) * (1 - min));
  };
  const up = (e) => {
    if (!drag.current || drag.current.id !== e.pointerId) return;
    drag.current = null;
    release();
  };
  const pos = (x) => (1 - (x - min) / (1 - min)) * 100; // % from the top
  const pct = pos(v);
  const base = pos(vol ? 0 : 0); // the fill starts at the bottom (volume) or the middle (filter)
  const lo = Math.min(base, pct);
  const hi = Math.max(base, pct);
  const cls = vol ? `fader--vol ${v > home + 0.001 ? 'is-hot' : ''}` : v < -0.02 ? 'is-lp' : v > 0.02 ? 'is-hp' : '';
  return (
    <div
      ref={ref}
      className={`fader ${cls}`}
      role="slider"
      aria-label={label}
      aria-valuemin={vol ? 0 : -100}
      aria-valuemax={100}
      aria-valuenow={Math.round(v * 100)}
      onPointerDown={down}
      onPointerMove={move}
      onPointerUp={up}
      onPointerCancel={up}
    >
      <span className="fader__end fader__end--top">{vol ? '+6' : 'alto'}</span>
      <span className="fader__track" />
      <span className="fader__mid" style={{ top: `${pos(home)}%` }} />
      <span className="fader__fill" style={{ top: `${lo}%`, height: `${hi - lo}%` }} />
      <span className="fader__thumb" style={{ top: `${pct}%` }} />
      <span className="fader__end fader__end--bot">{vol ? '-∞' : 'basso'}</span>
    </div>
  );
}

function Strip({ name, color, gen, on, value, valueLabel, vol, onFader, children, foot }) {
  return (
    <div className={`fxm__strip ${gen ? 'fxm__strip--gen' : ''} ${on ? 'is-on' : ''}`} style={{ '--track': color }}>
      <div className="fxm__name">
        <span className="fxm__dot" />
        <span>{name}</span>
      </div>
      <div className="fxm__val">{valueLabel}</div>
      <Fader value={value} onChange={onFader} label={`${vol ? 'Volume' : 'Filtro'} ${name}`} vol={vol} />
      <div className="fxm__kills">{children}</div>
      <div className="fxm__foot">{foot}</div>
    </div>
  );
}

const fxOf = (o) => (o ? { fil: o.fil || 0, lo: o.lo ?? 1, mid: o.mid ?? 1, hi: o.hi ?? 1 } : { fil: 0, lo: 1, mid: 1, hi: 1 });
const fxOn = (fx) => fx.fil !== 0 || fx.lo !== 1 || fx.mid !== 1 || fx.hi !== 1;
const secHasFx = (l) => l.sections.some((x) => (x.fil || 0) !== 0 || (x.lo ?? 1) !== 1 || (x.mid ?? 1) !== 1 || (x.hi ?? 1) !== 1);

function Kills({ fx, onEq }) {
  return BANDS.map((b, i) => {
    const g = fx[b.key];
    return (
      <button
        key={b.key}
        type="button"
        className={`fxm__kill ${g === 0 ? 'is-kill' : g !== 1 ? 'is-part' : ''}`}
        onClick={() => onEq(i, g === 0 ? 1 : 0)}
        title={`${b.name}: ${g === 0 ? 'tolti (tocca per rimetterli)' : 'tocca per toglierli'}`}
      >
        {b.label}
      </button>
    );
  });
}

function FxStrips({ state, send, push, onDetail }) {
  const loopers = state?.loopers || [];
  // REAPER: "Generale" is its own master FX on top of the tracks. Without it (older bridge,
  // the plug-in) it falls back to the old way: the same values to every track.
  const master = !!state?.gfx;
  const gen = master ? fxOf(state.gfx) : fxOf(loopers[0]);
  return (
    <>
      <Strip
        name="Generale"
        color="var(--accent)"
        gen
        on={fxOn(gen)}
        value={gen.fil}
        valueLabel={filLabel(gen.fil)}
        onFader={(v) =>
          master ? push('g:f', 0, CMD.GFX_FILTER, filterArg(v)) : push('g:f', ALL_LOOPERS, CMD.FILTER, filterArg(v))
        }
        foot={
          <button type="button" className="fxm__small" disabled={!fxOn(gen)}
            onClick={() => (master ? send(0, CMD.GFX_RESET) : send(ALL_LOOPERS, CMD.FX_RESET, 0))}>
            Azzera
          </button>
        }
      >
        <Kills fx={gen} onEq={(b, g) => (master ? send(0, CMD.GFX_EQ, eqArg(b, g)) : send(ALL_LOOPERS, CMD.EQ, eqArg(b, g)))} />
      </Strip>
      {loopers.map((l) => {
        const fx = fxOf(l);
        const sec = secHasFx(l);
        return (
          <Strip
            key={l.id}
            name={l.name}
            color={l.color || 'var(--accent)'}
            on={fxOn(fx)}
            value={fx.fil}
            valueLabel={filLabel(fx.fil)}
            onFader={(v) => push(`${l.id}:f`, l.id, CMD.FILTER, filterArg(v))}
            foot={
              <>
                <button type="button" className="fxm__small" disabled={!fxOn(fx)} onClick={() => send(l.id, CMD.FX_RESET, 0)}>
                  Azzera
                </button>
                <button type="button" className={`fxm__small ${sec ? 'is-on' : ''}`} onClick={() => onDetail(l.id)}>
                  Sezioni{sec ? ' •' : ''}
                </button>
              </>
            }
          >
            <Kills fx={fx} onEq={(b, g) => send(l.id, CMD.EQ, eqArg(b, g))} />
          </Strip>
        );
      })}
    </>
  );
}

function VolStrips({ state, send, push }) {
  const loopers = state?.loopers || [];
  const vol = state.vol;
  const byId = new Map((vol.l || []).map((x) => [x.id, x]));
  const unity = (g) => Math.abs(g - 1) < 0.001;
  const drums = state?.drums;
  const machines = state?.machines || [];
  return (
    <>
      <Strip
        name="Generale"
        color="var(--accent)"
        gen
        vol
        on={!unity(vol.m)}
        value={volPos(vol.m)}
        valueLabel={dbLabel(vol.m)}
        onFader={(p) => push('v:0', 0, CMD.VOL, gainArg(volGain(p)))}
        foot={
          <button type="button" className="fxm__small" disabled={unity(vol.m)} onClick={() => send(0, CMD.VOL, gainArg(1))}>
            0 dB
          </button>
        }
      />
      {loopers.map((l) => {
        const x = byId.get(l.id);
        if (!x) return null;
        return (
          <Strip
            key={l.id}
            name={l.name}
            color={l.color || 'var(--accent)'}
            vol
            on={!unity(x.g)}
            value={volPos(x.g)}
            valueLabel={dbLabel(x.g)}
            onFader={(p) => push(`v:${l.id}`, l.id, CMD.VOL, gainArg(volGain(p)))}
            foot={
              <button type="button" className="fxm__small" disabled={unity(x.g)} onClick={() => send(l.id, CMD.VOL, gainArg(1))}>
                0 dB
              </button>
            }
          >
            <button
              type="button"
              className={`fxm__kill fxm__mute ${x.m ? 'is-kill' : ''}`}
              onClick={() => send(l.id, CMD.TRACK_MUTE, x.m ? 0 : 1)}
              title={x.m ? 'Muta: tocca per riaccenderla' : 'Muta la traccia'}
            >
              Mute
            </button>
          </Strip>
        );
      })}
      {(vol.d || []).map((d) => (
        <Strip
          key={`d${d.i}`}
          name={d.name}
          color="var(--c-play)"
          vol
          on={!unity(d.g)}
          value={volPos(d.g)}
          valueLabel={dbLabel(d.g)}
          onFader={(p) => push(`d:${d.i}`, d.i, CMD.VOL_DRUM, gainArg(volGain(p)))}
          foot={
            <button type="button" className="fxm__small" disabled={unity(d.g)} onClick={() => send(d.i, CMD.VOL_DRUM, gainArg(1))}>
              0 dB
            </button>
          }
        >
          {(() => {
            const m = machines.find((x) => x.id === d.i);
            if (m) {
              return (
                <button
                  type="button"
                  className={`fxm__kill fxm__mute ${m.mute ? 'is-kill' : ''} ${m.pend >= 0 ? 'is-part' : ''}`}
                  onClick={() => send(ALL_LOOPERS, CMD.MACHINE_ONOFF, machineArg(m.id, 2))}
                  title="Questa drum machine accesa / spenta, a fine bar"
                >
                  {m.mute ? '▶ Accendi' : '❚❚ Spegni'}
                </button>
              );
            }
            return drums ? (
              <button
                type="button"
                className={`fxm__kill fxm__mute ${drums.mute ? 'is-kill' : ''} ${drums.pend >= 0 ? 'is-part' : ''}`}
                onClick={() => send(ALL_LOOPERS, CMD.DRUMS)}
                title="Drum in pausa / in play, a fine bar (tutte le drum insieme, come il tasto Drum)"
              >
                {drums.mute ? '▶ Drum' : '❚❚ Drum'}
              </button>
            ) : null;
          })()}
        </Strip>
      ))}
    </>
  );
}

export default function FxMixer({ state, send, onDetail, onClose }) {
  const push = useKnobSender(send);
  const canVol = !!state?.vol;           // REAPER: the track faders; plug-in: the gain of every GL-8 / GL-8 Drum
  const [mode, setMode] = useState(readMode);
  const page = canVol ? mode : 'fx';
  const choose = (m) => {
    setMode(m);
    try {
      window.localStorage.setItem(MODE_KEY, m);
    } catch {}
  };

  return (
    <div className="overlay" onClick={onClose}>
      <div className="sheet sheet--fxm" onClick={(e) => e.stopPropagation()}>
        <div className="sheet__head">
          <h2 className="sheet__title">Mixer</h2>
          {canVol && (
            <div className="fxm__modes" role="tablist">
              <button type="button" role="tab" aria-selected={page === 'fx'} className={`chip ${page === 'fx' ? 'is-on' : ''}`} onClick={() => choose('fx')}>
                Filtri
              </button>
              <button type="button" role="tab" aria-selected={page === 'vol'} className={`chip ${page === 'vol' ? 'is-on' : ''}`} onClick={() => choose('vol')}>
                Volumi
              </button>
            </div>
          )}
          <button type="button" className="chip" onClick={onClose}>
            Chiudi
          </button>
        </div>
        <div className={`fxm fxm--${page}`}>
          {page === 'vol' ? (
            <VolStrips state={state} send={send} push={push} />
          ) : (
            <FxStrips state={state} send={send} push={push} onDetail={onDetail} />
          )}
        </div>
        <div className="sheet__foot">
          {page === 'fx' && (
            <HoldButton ms={700} className="chip chip--danger" onHold={() => send(ALL_LOOPERS, CMD.FX_RESET, 9)}>
              Azzera tutto
            </HoldButton>
          )}
          <span className="muted">
            {page === 'vol'
              ? state?.host === 'vst3'
                ? 'Il volume di ogni GL-8 (quello che suoni e i suoi loop) e delle macchine (il loro GL-8 Drum). Generale = tutti i GL-8. Doppio tocco = 0 dB.'
                : 'I fader di REAPER: tutta la traccia (quello che suoni e i suoi loop). Generale = il master. Doppio tocco = 0 dB.'
              : `Filtro: su = alto (passa-alto), giù = basso (passa-basso), doppio tocco = aperto. B M A toglie bassi, medi, alti.${
                  state?.gfx ? ' Generale si somma a quello delle tracce.' : ''
                }`}
          </span>
        </div>
      </div>
    </div>
  );
}
