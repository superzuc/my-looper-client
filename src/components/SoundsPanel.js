import { useState } from 'react';
import { ALL_LOOPERS, CMD, machineArg } from '../lib/protocol';

// Drum pattern and synth sound from the looper, without opening the scaletta.
// The settings (numerazione, anticipo, salvare i suoni) stay in Scaletta → Drum machine / Synth.
const QUICK = Array.from({ length: 24 }, (_, i) => i + 1);
const QUICK_M = Array.from({ length: 16 }, (_, i) => i + 1);

// the plug-in (Ableton): any number of machines, each with its audio on / off, MIDI start / stop
// and pattern (Program Change or the UNO's SysEx). No synth.
function VstMachines({ state, send }) {
  const machines = state?.machines || [];
  const [num, setNum] = useState({});
  if (!machines.length) return <span className="muted">Nessuna macchina: metti un "GL-8 Drum" sulla traccia della drum machine.</span>;
  return (
    <>
      <div className="snd__machs">
        {machines
          .filter((m) => m.gates > 0)
          .map((m) => (
            <button
              key={m.id}
              type="button"
              className={`snd__mach ${m.mute ? '' : 'is-on'} ${m.pend >= 0 ? 'is-pending' : ''}`}
              onClick={() => send(ALL_LOOPERS, CMD.MACHINE_ONOFF, machineArg(m.id, 2))}
              title="Tocca: accesa / spenta, a fine bar"
            >
              <span className="snd__mach-dot" />
              <b>{m.name}</b>
              <small>{m.pend >= 0 ? (m.pend ? 'si spegne alla bar…' : 'si accende alla bar…') : m.mute ? 'spenta' : 'accesa'}</small>
            </button>
          ))}
      </div>
      {machines
        .filter((m) => m.port && (m.pat || m.ss))
        .map((m) => {
          const n = num[m.id] || (m.last > 16 ? m.last : 17);
          return (
            <div className="snd__mblock" key={`m${m.id}`}>
              <div className="snd__sub">
                {m.name}
                {m.last > 0 ? <span className="muted"> · pattern {m.last}</span> : null}
                {!m.open ? <span className="muted"> · porta MIDI non aperta</span> : null}
              </div>
              {m.ss && (
                <div className="snd__row">
                  <button
                    type="button"
                    className={`chip chip--sm ${m.run === 1 ? 'is-on' : ''}`}
                    onClick={() => send(ALL_LOOPERS, CMD.MACHINE_RUN, machineArg(m.id, m.run === 1 ? 0 : 1))}
                  >
                    {m.run === 1 ? '■ Stop MIDI' : '▶ Start MIDI'}
                  </button>
                  <button type="button" className="chip chip--sm" onClick={() => send(ALL_LOOPERS, CMD.MACHINE_SYNC, m.id)}>
                    {m.sync > 0 ? `A tempo alla bar ${m.sync}…` : 'Rimettila a tempo'}
                  </button>
                  <span className="muted">alla prossima bar</span>
                </div>
              )}
              {m.pat && (
                <>
                  <div className="snd__pats snd__pats--m">
                    {QUICK_M.map((p) => (
                      <button
                        key={p}
                        type="button"
                        className={`snd__pat ${m.last === p ? 'is-on' : ''}`}
                        onClick={() => send(ALL_LOOPERS, CMD.MACHINE_PATTERN, machineArg(m.id, p))}
                      >
                        {p}
                      </button>
                    ))}
                  </div>
                  <div className="snd__row">
                    <span>Altro pattern</span>
                    <input
                      className="show-name drumbox__num"
                      type="number"
                      min="1"
                      max={m.pat === 'uno' ? 100 : 128}
                      value={n}
                      onChange={(e) => setNum({ ...num, [m.id]: Number(e.target.value) })}
                    />
                    <button
                      type="button"
                      className={`chip chip--sm ${m.last === n ? 'is-on' : ''}`}
                      onClick={() => send(ALL_LOOPERS, CMD.MACHINE_PATTERN, machineArg(m.id, Math.max(1, Math.min(128, n | 0))))}
                    >
                      Vai
                    </button>
                    <span className="muted">{m.pat === 'uno' ? 'cambia subito' : 'la macchina cambia a fine pattern'}</span>
                  </div>
                </>
              )}
            </div>
          );
        })}
    </>
  );
}

export default function SoundsPanel({ state, send, onClose }) {
  const vst = state?.host === 'vst3';
  const drums = state?.drums;
  const uno = drums?.uno;
  const synth = state?.synth;
  const [n, setN] = useState(uno?.last > 24 ? uno.last : 25);
  const last = uno?.last || 0;
  const drumsOff = !!(drums && drums.mute);
  const drumsPend = !!(drums && drums.pend >= 0);
  const syncing = !!(drums && drums.sync && drums.sync.bar > 0);
  const go = (p) => send(ALL_LOOPERS, CMD.UNO_PATTERN, Math.max(1, Math.min(100, p | 0)));

  return (
    <div className="overlay" onClick={onClose}>
      <div className="sheet sheet--snd" onClick={(e) => e.stopPropagation()}>
        <div className="sheet__head">
          <h2 className="sheet__title">{vst ? 'Drum machine' : 'Drum e synth'}</h2>
          <button type="button" className="chip" onClick={onClose}>
            Chiudi
          </button>
        </div>

        <section className="snd">
          <div className="snd__head">
            <strong>{vst ? 'Tutte le macchine' : 'Drum machine'}</strong>
            {!vst && (
              <span className="muted">
                {!uno ? 'nessuna drum' : uno.dev >= 0 ? uno.name : 'UNO Drum non trovata tra le uscite MIDI'}
                {last > 0 ? ` · pattern ${last}` : ''}
              </span>
            )}
          </div>
          {drums && (
            <div className="snd__row">
              <button
                type="button"
                className={`chip ${drumsOff ? '' : 'is-on'} ${drumsPend ? 'is-pending' : ''}`}
                disabled={!drums.n}
                onClick={() => send(ALL_LOOPERS, CMD.DRUMS)}
              >
                {drumsPend ? (drumsOff ? 'Riparte a fine bar…' : 'Pausa a fine bar…') : drumsOff ? '▶ Drum in play' : '❚❚ Drum in pausa'}
              </button>
              {!vst && (
                <button type="button" className={`chip ${syncing ? 'is-on' : ''}`} onClick={() => send(ALL_LOOPERS, CMD.DRUM_SYNC)}>
                  {syncing ? `A tempo alla bar ${drums.sync.bar}…` : 'Rimettila a tempo'}
                </button>
              )}
            </div>
          )}
          {vst && <VstMachines state={state} send={send} />}
          {!vst && (state?.machines || []).length > 1 && (
            <div className="snd__machs">
              {state.machines.map((m) => (
                <button
                  key={m.id}
                  type="button"
                  className={`snd__mach ${m.mute ? '' : 'is-on'} ${m.pend >= 0 ? 'is-pending' : ''}`}
                  onClick={() => send(ALL_LOOPERS, CMD.MACHINE_ONOFF, machineArg(m.id, 2))}
                  title="Tocca: accesa / spenta, a fine bar"
                >
                  <span className="snd__mach-dot" />
                  <b>{m.name}</b>
                  <small>{m.pend >= 0 ? (m.pend ? 'si spegne alla bar…' : 'si accende alla bar…') : m.mute ? 'spenta' : 'accesa'}</small>
                </button>
              ))}
            </div>
          )}
          {!vst &&
            (state?.machines || [])
              .filter((m) => m.pat > 0 && m.pat <= 16)
              .map((m) => (
                <div className="snd__row snd__row--mpat" key={`p${m.id}`}>
                  <span>Pattern {m.name}</span>
                  {Array.from({ length: m.pat }, (_, i) => i + 1).map((n) => (
                    <button
                      key={n}
                      type="button"
                      className={`snd__pat snd__pat--sm ${m.last === n ? 'is-on' : ''}`}
                      onClick={() => send(ALL_LOOPERS, CMD.MACHINE_PATTERN, machineArg(m.id, n))}
                    >
                      P{n}
                    </button>
                  ))}
                  <span className="muted">a fine giro</span>
                </div>
              ))}
          {!vst &&
            (state?.machines || [])
              .filter((m) => m.banks && m.banks.length > 0)
              .map((m) => (
                <div className="snd__row snd__row--mbank" key={`b${m.id}`}>
                  <span>Banca {m.name}</span>
                  {m.banks.map((name, i) => (
                    <button
                      key={name}
                      type="button"
                      className={`chip chip--sm snd__bank ${m.bank === i ? 'is-on' : ''}`}
                      onClick={() => send(ALL_LOOPERS, CMD.MACHINE_BANK, machineArg(m.id, i))}
                    >
                      {name}
                    </button>
                  ))}
                  <span className="muted">a fine giro</span>
                </div>
              ))}
          {!vst && uno && uno.err ? <div className="show-warn">{uno.err}</div> : null}
          {!vst && (
            <>
              <div className="snd__sub">Pattern {uno && uno.dev >= 0 ? uno.name : 'UNO'}</div>
              <div className="snd__pats">
                {QUICK.map((p) => (
                  <button key={p} type="button" className={`snd__pat ${last === p ? 'is-on' : ''}`} onClick={() => go(p)}>
                    {p}
                  </button>
                ))}
              </div>
              <div className="snd__row">
                <span>Altro pattern</span>
                <input
                  className="show-name drumbox__num"
                  type="number"
                  min="1"
                  max="100"
                  value={n}
                  onChange={(e) => setN(Number(e.target.value))}
                />
                <button type="button" className={`chip chip--sm ${last === n ? 'is-on' : ''}`} onClick={() => go(n)}>
                  Vai
                </button>
                <span className="muted">il cambio parte subito, come "Vai adesso" della scaletta</span>
              </div>
            </>
          )}
        </section>

        {!vst && (
          <section className="snd">
            <div className="snd__head">
              <strong>Synth</strong>
              <span className="muted">
                {!synth || !synth.ok ? 'non trovo una traccia "synth" con Splice INSTRUMENT o LABS' : synth.fx}
                {synth?.cur ? ` · ora: ${synth.cur}` : ''}
              </span>
            </div>
            {synth && synth.ok && (
              <div className="snd__sounds">
                {synth.list.length === 0 && (
                  <span className="muted">Nessun suono salvato: scegli il suono nel synth e salvalo da Scaletta → Synth.</span>
                )}
                {synth.list.map((x) => (
                  <button
                    key={x.id}
                    type="button"
                    className={`snd__sound ${synth.cur === x.name ? 'is-on' : ''}`}
                    onClick={() => send(ALL_LOOPERS, CMD.SYNTH_LOAD, x.id)}
                  >
                    {x.name}
                  </button>
                ))}
              </div>
            )}
            {synth?.msg ? <div className="muted">{synth.msg}</div> : null}
          </section>
        )}
      </div>
    </div>
  );
}
