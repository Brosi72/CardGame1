import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

const db = new PGlite();
const sql = await readFile(new URL('../supabase/migrations/202612030001_game.sql', import.meta.url), 'utf8');
await db.exec(`
  create role anon;
  create role authenticated;
  create schema auth;
  create function auth.uid() returns uuid language sql as
    'select nullif(current_setting(''request.jwt.claim.sub'', true), '''')::uuid';
`);
await db.exec(sql);
await db.exec(await readFile(new URL('../supabase/migrations/202612030002_points_replenish.sql', import.meta.url), 'utf8'));
await db.exec(await readFile(new URL('../supabase/migrations/202612030003_picks_mazo_es.sql', import.meta.url), 'utf8'));
await db.exec(await readFile(new URL('../supabase/migrations/202612030004_tiempo_de_ronda.sql', import.meta.url), 'utf8'));
await db.exec(await readFile(new URL('../supabase/migrations/202612030005_salas_grandes.sql', import.meta.url), 'utf8'));

const alex = '00000000-0000-4000-8000-000000000001';
const vero = '00000000-0000-4000-8000-000000000002';
const dani = '00000000-0000-4000-8000-000000000003';
const luca = '00000000-0000-4000-8000-000000000004';

async function game(id, action, room = null, { name, mode, card, choice, round, cards, multi } = {}) {
  const updated = cards !== undefined || multi;
  const query = updated
    ? 'select public.fuera_game_v2($1,$2,$3,$4,$5,$6,$7) as room'
    : 'select public.fuera_game($1,$2,$3,$4,$5,$6,$7) as room';
  return db.transaction(async tx => {
    await tx.exec('set local role authenticated');
    await tx.query("select set_config('request.jwt.claim.sub', $1, true)", [id]);
    const { rows } = await tx.query(query,
      [action, room, name ?? null, mode ?? null, (updated ? cards : card) ?? null, choice ?? null, round ?? null]);
    return rows[0].room;
  });
}

async function setup(mode, pickCount) {
  const { code } = await game(alex, 'create', null, { name: 'Alex', mode, multi: !!pickCount });
  await assert.rejects(game(alex, 'start', code), /al menos dos/);
  await assert.rejects(game(dani, 'state', code), /Únete/);
  await game(vero, 'join', code, { name: 'Vero' });
  await assert.rejects(game(dani, 'join', code, { name: 'VERO' }), /ya está en uso/);
  await game(dani, 'join', code, { name: 'Dani' });
  await assert.rejects(game(vero, 'start', code), /anfitrión/);
  if (pickCount) {
    await db.query('insert into fuera.used_prompts select $1,id from fuera.prompts where pick_count<>$2', [code, pickCount]);
  }
  await game(alex, 'start', code);
  await assert.rejects(game(luca, 'join', code, { name: 'Luca' }), /ya ha empezado/);
  return code;
}

async function askAllToPlay(code) {
  const states = await Promise.all([alex, vero, dani].map(id => game(id, 'state', code)));
  for (const [i, id] of [alex, vero, dani].entries()) {
    const { hand, round } = states[i];
    if (hand.length) await game(id, 'play', code, { card: hand[0].id, round });
  }
}

async function voteForAlex(code) {
  const a = await game(alex, 'state', code);
  const own = a.entries.find(entry => entry.mine);
  const other = a.entries.find(entry => !entry.mine);
  await game(alex, 'vote', code, { choice: other?.id, round: a.round });
  await game(vero, 'vote', code, { choice: own.id, round: a.round });
  return game(dani, 'vote', code, { choice: own.id, round: a.round });
}

test('reparte manos únicas, oculta la identidad, valida votos y aplica una pérdida por voto', async () => {
  const code = await setup('elimination');
  const first = await game(alex, 'state', code);
  const v = await game(vero, 'state', code);
  const d = await game(dani, 'state', code);
  assert.equal(first.phase, 'pick');
  assert.equal(new Set([...first.hand, ...v.hand, ...d.hand].map(card => card.id)).size, 18);
  assert.equal(Math.round((Date.parse(first.deadline) - Date.parse(first.serverTime)) / 1000), 60);
  await assert.rejects(game(alex, 'play', code, { card: v.hand[0].id, round: 1 }), /tu mano/);
  await assert.rejects(game(alex, 'reroll', code, { round: 1 }), /una o dos/);
  await askAllToPlay(code);
  const choosing = await game(alex, 'state', code);
  assert.equal(choosing.phase, 'vote');
  assert.equal(Math.round((Date.parse(choosing.deadline) - Date.parse(choosing.serverTime)) / 1000), 105);
  assert.equal(choosing.entries.length, 3);
  assert(choosing.entries.every(entry => entry.author === null && entry.votes === null));
  const own = choosing.entries.find(entry => entry.mine);
  const others = choosing.entries.filter(entry => !entry.mine);
  await assert.rejects(game(alex, 'vote', code, { choice: own.id, round: 1 }), /otro jugador/);
  await game(alex, 'vote', code, { choice: others[0].id, round: 1 });
  await assert.rejects(game(alex, 'vote', code, { choice: others[1].id, round: 1 }), /Ya has votado/);
  await game(vero, 'vote', code, { choice: own.id, round: 1 });
  const result = await game(dani, 'vote', code, { choice: own.id, round: 1 });
  assert.equal(result.phase, 'results');
  assert.equal(result.entries.find(entry => entry.id === own.id).author, 'Alex');
  assert.equal(result.entries.find(entry => entry.id === own.id).votes, 2);
  assert.equal(result.players.find(player => player.name === 'Alex').handSize, 4);
  await game(alex, 'next', code, { round: 1 });
  await askAllToPlay(code);
  await voteForAlex(code);
  const before = await game(alex, 'next', code, { round: 2 });
  assert.equal(before.hand.length, 2);
  let current = before;
  for (let remaining = 2; remaining >= 0; remaining--) {
    const changed = await game(alex, 'reroll', code, { round: 3 });
    assert.equal(changed.rerolls, remaining);
    assert.equal(changed.hand.length, 2);
    assert(changed.hand.every(card => !current.hand.some(old => old.id === card.id)));
    current = changed;
  }
  await assert.rejects(game(alex, 'reroll', code, { round: 3 }), /tres cambios/);
  await assert.rejects(game(alex, 'play', code, { card: current.hand[0].id, round: 2 }), /ya ha cambiado/);
  await askAllToPlay(code);
  const third = await voteForAlex(code);
  assert.equal(third.players.find(player => player.name === 'Alex').handSize, 0);
});

test('repone una carta por jugada en modo Puntos, puntúa cinco rondas y protege las manos', async () => {
  const code = await setup('points');
  const start = await game(alex, 'state', code);
  const prompts = new Set([start.prompt]);
  for (let round = 1; round <= 5; round++) {
    const players = [alex, vero, dani];
    const before = await Promise.all(players.map(id => game(id, 'state', code)));
    await askAllToPlay(code);
    const after = await Promise.all(players.map(id => game(id, 'state', code)));
    const played = new Set(before.map(state => state.hand[0].id));
    for (const [index, state] of after.entries()) {
      assert.equal(state.hand.length, 6);
      assert.equal(state.played, before[index].hand[0].id);
      assert(state.hand.every(card => !played.has(card.id)));
      assert.equal(state.hand.filter(card => before[index].hand.some(old => old.id === card.id)).length, 5);
    }
    assert.equal(new Set(after.flatMap(state => state.hand.map(card => card.id))).size, 18);
    const result = await voteForAlex(code);
    assert.equal(result.players.find(player => player.name === 'Alex').score, round);
    assert.equal(result.phase, round === 5 ? 'finished' : 'results');
    const hand = (await game(alex, 'state', code)).hand;
    assert.deepEqual(hand, after[0].hand);
    if (round < 5) prompts.add((await game(alex, 'next', code, { round })).prompt);
  }
  assert.equal(prompts.size, 5);
  await assert.rejects(db.exec('set role authenticated; select * from fuera.plays'), /permission denied/);
  await db.exec('reset role');
  await assert.rejects(db.exec("set role anon; select public.fuera_game('state')"), /permission denied/);
  await db.exec('reset role');
});

test('los plazos cierran la elección y el voto aunque alguien no participe', async () => {
  const code = await setup('points');
  const start = await game(alex, 'state', code);
  const before = await game(vero, 'state', code);
  const played = await game(alex, 'play', code, { card: start.hand[0].id, round: 1 });
  assert.equal(played.phase, 'pick');
  assert.equal(played.hand.length, 6);
  assert(!played.hand.some(card => card.id === start.hand[0].id));
  await assert.rejects(game(alex, 'play', code, { card: played.hand[0].id, round: 1 }), /Ya has jugado/);
  assert.deepEqual((await game(alex, 'state', code)).hand, played.hand);
  await db.query("update fuera.rooms set deadline=clock_timestamp()-interval '1 second' where code=$1", [code]);
  const voting = await game(vero, 'state', code);
  assert.deepEqual(voting.hand, before.hand);
  assert.equal(voting.phase, 'vote');
  assert.deepEqual(voting.progress, { received: 0, eligible: 2 });
  assert.equal(voting.entries[0].author, null);
  await db.query("update fuera.rooms set deadline=clock_timestamp()-interval '1 second' where code=$1", [code]);
  const done = await game(vero, 'state', code);
  assert.equal(done.phase, 'results');
  assert.equal(done.entries[0].author, 'Alex');
  assert.equal(done.entries[0].votes, 0);
  assert(done.players.every(player => player.score === 0));
});

test('con dos jugadores se puede votar durante 90 segundos y el último voto cierra la fase', async () => {
  const { code } = await game(alex, 'create', null, { name: 'Alex', mode: 'points', multi: true });
  await game(vero, 'join', code, { name: 'Vero' });
  await game(alex, 'start', code);
  for (const id of [alex, vero]) {
    const { hand, pickCount, round } = await game(id, 'state', code);
    await game(id, 'play', code, { cards: hand.slice(0, pickCount).map(card => card.id), round });
  }

  const voting = await game(alex, 'state', code);
  assert.equal(voting.phase, 'vote');
  assert.equal(Math.round((Date.parse(voting.deadline) - Date.parse(voting.serverTime)) / 1000), 90);

  const first = await game(alex, 'vote', code, {
    choice: voting.entries.find(entry => !entry.mine).id,
    round: voting.round,
  });
  assert.equal(first.phase, 'vote');
  assert.equal(first.deadline, voting.deadline);

  const results = await game(vero, 'vote', code, {
    choice: voting.entries.find(entry => entry.mine).id,
    round: voting.round,
  });
  assert.equal(results.phase, 'results');
  assert.equal(results.deadline, null);
});

test('una sala de veinte completa un Pick 3 de Puntos con manos distintas y progreso anónimo', async () => {
  const participants = Array.from({ length: 20 }, (_, i) =>
    '00000000-0000-4000-8000-' + String(i + 100).padStart(12, '0'));
  const [host] = participants;
  const { code, capacity } = await game(host, 'create', null, { name: 'Jugador 1', mode: 'points', multi: true });
  assert.equal(capacity, 20);
  await Promise.all(participants.slice(1).map((player, index) =>
    game(player, 'join', code, { name: 'Jugador ' + (index + 2), multi: true })));
  await assert.rejects(game(luca, 'join', code, { name: 'Jugador 21' }), /llena/);
  await db.query('insert into fuera.used_prompts select $1,id from fuera.prompts where pick_count<>3', [code]);
  const start = await game(host, 'start', code);
  assert.equal(start.pickCount, 3);
  assert.deepEqual(start.progress, { received: 0, eligible: 20 });

  const hands = await Promise.all(participants.map(player => game(player, 'state', code)));
  assert.equal(new Set(hands.flatMap(state => state.hand.map(card => card.id))).size, 120);
  const choices = hands.map(state => state.hand.slice(0, 3).map(card => card.id));
  const plays = await Promise.all(participants.map((player, i) =>
    game(player, 'play', code, { cards: choices[i], round: 1 })));
  assert(plays.some(state => state.progress?.received === 10 && state.progress.eligible === 20));

  const voting = await Promise.all(participants.map(player => game(player, 'state', code)));
  const { entries, deadline, serverTime } = voting[0];
  assert.equal(entries.length, 20);
  assert(entries.every(entry => entry.author === null && entry.votes === null));
  assert.equal(Math.round((Date.parse(deadline) - Date.parse(serverTime)) / 1000), 360);
  assert.deepEqual(voting[0].progress, { received: 0, eligible: 20 });
  const playedCards = new Set(choices.flat());
  const replacements = voting.flatMap(state => state.hand.map(card => card.id));
  assert(voting.every(state => state.hand.length === 6));
  assert.equal(new Set(replacements).size, 120);
  assert(replacements.every(card => !playedCards.has(card)));

  const results = await Promise.all(participants.map((player, i) =>
    game(player, 'vote', code, { choice: voting[i].entries.find(entry => !entry.mine).id, round: 1 })));
  assert(results.some(state => state.progress?.received === 19 && state.progress.eligible === 20));
  assert.equal(results.find(state => state.phase === 'results')?.deadline, null);
});

test('Pick 2 y Pick 3 mantienen el orden, cuentan una jugada y aplican las reglas de cada modo', async () => {
  for (const [mode, required] of [['points', 2], ['elimination', 3]]) {
    const code = await setup(mode, required);
    const start = await game(alex, 'state', code);
    assert.equal(start.pickCount, required);
    const ordered = start.hand.slice(0, required).reverse();
    const ids = ordered.map(card => card.id);
    await assert.rejects(game(alex, 'play', code, { cards: ids.slice(1), round: 1 }), /Elige .* cartas/);
    await assert.rejects(game(alex, 'play', code, { cards: ids.map(() => ids[0]), round: 1 }), /cartas distintas/);
    const first = await game(alex, 'play', code, { cards: ids, round: 1 });
    assert.deepEqual(first.playedCards, ids);
    assert.equal(first.hand.length, 6);
    assert.equal(first.hand.filter(card => ids.includes(card.id)).length, mode === 'points' ? 0 : required);
    for (const id of [vero, dani]) {
      const state = await game(id, 'state', code);
      await game(id, 'play', code, { cards: state.hand.slice(0, required).map(card => card.id), round: 1 });
    }
    const vote = await game(alex, 'state', code);
    assert.equal(vote.entries.length, 3);
    assert(vote.entries.every(entry => entry.author === null && entry.answers.length === required));
    const own = vote.entries.find(entry => entry.mine);
    assert.deepEqual(own.answers, ordered.map(card => card.body));
    const result = await voteForAlex(code);
    assert.equal(result.entries.find(entry => entry.id === own.id).votes, 2);
    const final = await game(alex, 'state', code);
    if (mode === 'points') {
      assert.equal(final.players.find(player => player.mine).score, 1);
      assert.deepEqual(final.hand, first.hand);
    } else {
      assert.equal(final.hand.length, 4);
      assert(final.hand.some(card => card.id === ids[2]));
      assert(final.hand.every(card => !ids.slice(0, 2).includes(card.id)));
    }
  }
});
