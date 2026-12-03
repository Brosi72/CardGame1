import { Component, OnDestroy, computed, provideZonelessChangeDetection, signal } from '@angular/core';
import { bootstrapApplication } from '@angular/platform-browser';
import { createClient } from '@supabase/supabase-js';
import { suggestAnswer } from './answer-hint.mjs';
import { config } from './config.generated';

type Mode = 'elimination' | 'points';
type Phase = 'lobby' | 'pick' | 'vote' | 'results' | 'finished';
type Card = { id: number; body: string };
type Player = { id: string; name: string; mine: boolean; host: boolean; score: number; handSize: number };
type Entry = { id: string; answers: string[]; mine: boolean; author: string | null; votes: number | null };
type Room = {
  code: string; mode: Mode; phase: Phase; round: number; deadline: string | null;
  serverTime: string; host: boolean; prompt: string | null; pickCount: number; players: Player[];
  hand: Card[]; rerolls: number; playedCards: number[]; voted: string | null; entries: Entry[];
  capacity?: number; progress?: { received: number; eligible: number } | null;
};

@Component({
  selector: 'game-root',
  templateUrl: './game.html',
})
class Game implements OnDestroy {
  private readonly client = config.url && config.key ? createClient(config.url, config.key) : null;
  readonly configured = !!this.client;
  readonly canShare = typeof navigator.share === 'function';
  readonly room = signal<Room | null>(null);
  readonly error = signal('');
  readonly busy = signal(false);
  readonly connecting = signal(false);
  readonly disconnected = signal(false);
  readonly copied = signal(false);
  readonly index = signal(0);
  readonly selected = signal<number[]>([]);
  readonly seconds = signal(0);
  readonly clockText = computed(() => {
    const seconds = this.seconds();
    return Math.floor(seconds / 60) + ':' + String(seconds % 60).padStart(2, '0');
  });
  readonly invite = signal(location.pathname.match(/^\/sala\/([a-f0-9]{10})\/?$/i)?.[1]?.toUpperCase() ?? '');
  readonly screen = signal<'create' | 'join'>(this.invite() ? 'join' : 'create');
  readonly mode = signal<Mode>('elimination');
  readonly hintOpen = signal(false);
  readonly rosterOpen = signal(false);
  readonly slideDistance = signal(0);
  readonly drag = signal({ x: 0, y: 0 });
  readonly segments = computed(() => (this.room()?.prompt ?? '').split('___'));
  readonly previewAnswers = computed(() => {
    const hand = this.room()?.hand ?? [];
    return this.selected().map(id => hand.find(card => card.id === id)?.body);
  });
  readonly hint = computed(() => {
    const room = this.room();
    const selected = this.selected();
    if (!room?.prompt || room.phase !== 'pick' || room.playedCards.length || selected.length >= room.pickCount) return null;
    return suggestAnswer(room.prompt, selected.length, room.hand, selected);
  });
  readonly mostVotes = computed(() => Math.max(0, ...(this.room()?.entries ?? []).map(entry => entry.votes ?? 0)));

  formatAnswer(answer: string, precedingText = '', firstSegment = true): string {
    const prefix = precedingText.trimEnd().replace(/[¿¡«“"'(]+$/u, '').trimEnd();
    const capitalize = (firstSegment && prefix.length === 0) || /[.:]$/u.test(prefix);

    return answer.trim().replace(/\.+$/u, '').replace(
      /^([¿¡«“"'(]*)(\p{L})/u,
      (_, opening: string, first: string) =>
        opening + (capitalize ? first.toUpperCase() : first.toLowerCase()),
    );
  }

  private votingEntries(room: Room): Entry[] {
    if (room.phase !== 'vote') {
      return [...room.entries].sort((a, b) => (b.votes ?? 0) - (a.votes ?? 0));
    }

    const viewer = room.players.find(player => player.mine);
    if (!viewer || room.entries.length === 0) return room.entries;

    return room.entries
      .filter(entry => !entry.mine)
      .map(entry => {
        // La clave da a cada votante un orden estable para estas jugadas.
        const key = `${viewer.id}:${entry.id}`;
        let rank = 2166136261;

        for (const char of key) {
          rank = Math.imul(rank ^ char.charCodeAt(0), 16777619);
        }

        return { entry, rank: rank >>> 0 };
      })
      .sort((a, b) => a.rank - b.rank || a.entry.id.localeCompare(b.entry.id))
      .map(({ entry }) => entry);
  }

  name = '';
  code = this.invite();
  private syncing = false;
  private revision = 0;
  private gesture: { x: number; y: number; pointer: number } | null = null;
  private timeOffset = 0;
  private readonly syncTimer = setInterval(() => {
    if (this.room() && !this.syncing && !this.busy()) void this.request('state', {}, true);
  }, 1650 + Math.floor(Math.random() * 450));
  private readonly clockTimer = setInterval(() => this.updateClock(), 200);

  constructor() {
    const saved = this.invite() || localStorage.getItem('fuera:last-room');
    if (saved && this.client && localStorage.getItem('fuera:room:' + saved)) {
      this.connecting.set(true);
      void this.resume(saved);
    }
  }

  ngOnDestroy() {
    clearInterval(this.syncTimer);
    clearInterval(this.clockTimer);
  }

  async resume(code: string) {
    await this.request('state', { p_room: code });
    this.connecting.set(false);
  }

  submit(event: Event) {
    event.preventDefault();
    if (this.screen() === 'create') {
      void this.request('create', { p_name: this.name, p_mode: this.mode() });
    } else {
      const match = this.code.trim().match(/(?:^|\/sala\/)([a-f0-9]{10})\/?(?:[?#].*)?$/i);
      if (!match) {
        this.error.set('Introduce un código válido o pega el enlace de invitación.');
        return;
      }
      void this.request('join', { p_name: this.name, p_room: match[1] });
    }
  }

  async request(action: string, extra: Record<string, unknown> = {}, quiet = false) {
    if (!this.client || this.busy() || (quiet && this.syncing)) return;
    if (quiet) this.syncing = true;
    const revision = quiet ? this.revision : ++this.revision;
    if (!quiet) {
      this.error.set('');
      this.busy.set(true);
    }
    const before = this.room();
    try {
      if (!quiet) {
        const session = await this.client.auth.getSession();
        if (session.error) throw session.error;
        if (!session.data.session) {
          const guest = await this.client.auth.signInAnonymously();
          if (guest.error) throw guest.error;
        }
      }
      const started = Date.now();
      const result = await this.client.rpc('fuera_game_v2', {
        p_action: action, p_room: before?.code, p_round: before?.round, ...extra,
      });
      if (result.error) throw result.error;
      const next = result.data as Room;
      if (quiet && (this.revision !== revision || this.room() !== before)) return;
      this.timeOffset = Date.parse(next.serverTime) - (started + Date.now()) / 2;
      if (this.room()?.round !== next.round || this.room()?.phase !== next.phase) {
        this.index.set(0);
        this.selected.set([]);
        this.hintOpen.set(false);
        this.slideDistance.set(0);
        this.cancelGesture();
      }
      if (action === 'reroll' || next.playedCards.length) this.selected.set([]);
      next.entries = this.votingEntries(next);
      this.room.set(next);
      this.updateClock();
      this.disconnected.set(false);
      if (!before) {
        localStorage.setItem('fuera:last-room', next.code);
        localStorage.setItem('fuera:room:' + next.code, '1');
        history.replaceState(null, '', '/sala/' + next.code);
      }
    } catch (failure) {
      if (quiet) {
        if (this.revision === revision) this.disconnected.set(true);
      } else {
        const { message = '', code, status } = failure as { message?: string; code?: string; status?: number };
        if (status === 429) {
          this.error.set('Hay muchas conexiones a la vez. Espera un momento y vuelve a intentarlo.');
        } else {
          this.error.set(/^(?:[A-ZÁÉÍÓÚÑa-záéíóúñ¿]).*\.$/.test(message) && code === 'P0001'
            ? message : 'No se ha podido conectar. Inténtalo de nuevo.');
        }
      }
    } finally {
      if (quiet) this.syncing = false;
      else this.busy.set(false);
    }
  }

  private updateClock() {
    const deadline = this.room()?.deadline;
    this.seconds.set(deadline ? Math.max(0, Math.ceil((Date.parse(deadline) - Date.now() - this.timeOffset) / 1000)) : 0);
  }

  setScreen(screen: 'create' | 'join') {
    this.screen.set(screen);
    this.error.set('');
  }

  home(event: Event) {
    event.preventDefault();
    if (this.busy() || this.connecting()) return;
    this.room.set(null);
    this.invite.set('');
    this.code = '';
    this.setScreen('create');
    localStorage.removeItem('fuera:last-room');
    history.replaceState(null, '', '/');
  }

  async copyLink() {
    const current = this.room();
    if (!current) return;
    const link = location.origin + '/sala/' + current.code;
    try {
      await navigator.clipboard.writeText(link);
      this.copied.set(true);
      setTimeout(() => this.copied.set(false), 2000);
    } catch {
      const field = document.getElementById('invite-link') as HTMLInputElement | null;
      field?.focus();
      field?.select();
    }
  }

  async shareLink() {
    try {
      await navigator.share({ title: 'Cartas contra la humanidad', url: this.inviteLink });
    } catch (error) {
      if (!(error instanceof DOMException && error.name === 'AbortError')) await this.copyLink();
    }
  }

  get inviteLink() {
    return location.origin + '/sala/' + this.room()?.code;
  }

  get winners() {
    const current = this.room();
    if (!current) return '';
    if (current.mode === 'elimination') {
      return current.players.filter(p => p.handSize > 0).sort((a, b) => b.handSize - a.handSize)
        .filter((p, _, group) => p.handSize === group[0].handSize).map(p => p.name).join(' · ');
    }
    const highest = Math.max(...current.players.map(p => p.score));
    return highest > 0 ? current.players.filter(p => p.score === highest).map(p => p.name).join(' · ') : '';
  }

  selectCard(id: number, pickCount: number) {
    this.selected.update(cards => {
      if (cards.includes(id)) return cards.filter(card => card !== id);
      if (pickCount === 1) return [id];
      return cards.length < pickCount ? [...cards, id] : cards;
    });
  }

  move(delta: number, event?: Event) {
    event?.preventDefault();
    const count = this.room()?.entries.length ?? 0;
    if (count < 2) return;
    this.showEntry((this.index() + delta + count) % count, delta);
  }

  showEntry(position: number, direction = Math.sign(position - this.index())) {
    if (position === this.index()) return;
    this.slideDistance.set(direction * 30);
    this.index.set(position);
  }

  vote(entry: Entry) {
    const current = this.room();
    if (current?.phase === 'vote' && !entry.mine && !current.voted && this.seconds()) {
      void this.request('vote', { p_choice: entry.id });
    }
  }

  startGesture(event: PointerEvent) {
    if (!event.isPrimary || event.button !== 0) return;
    const element = event.currentTarget as HTMLElement;
    element.setPointerCapture(event.pointerId);
    this.gesture = { x: event.clientX, y: event.clientY, pointer: event.pointerId };
  }

  moveGesture(event: PointerEvent) {
    const start = this.gesture;
    if (!start || event.pointerId !== start.pointer) return;
    const dx = event.clientX - start.x;
    const dy = event.clientY - start.y;
    if (Math.abs(dx) > Math.abs(dy)) {
      this.drag.set({ x: Math.max(-35, Math.min(35, dx * 0.3)), y: 0 });
    } else {
      const current = this.room();
      const canVote = current?.phase === 'vote' && !current.voted && !!this.seconds();
      this.drag.set({ x: 0, y: canVote ? Math.max(-24, Math.min(0, dy * 0.3)) : 0 });
    }
  }

  endGesture(event: PointerEvent, entry: Entry) {
    const start = this.gesture;
    if (!start || event.pointerId !== start.pointer) return;
    this.cancelGesture();
    const dx = event.clientX - start.x;
    const dy = event.clientY - start.y;
    if (Math.abs(dx) >= 45 && Math.abs(dx) > Math.abs(dy)) this.move(dx < 0 ? 1 : -1);
    else if (dy < -55 && Math.abs(dy) > Math.abs(dx)) this.vote(entry);
  }

  cancelGesture() {
    this.gesture = null;
    this.drag.set({ x: 0, y: 0 });
  }
}

bootstrapApplication(Game, { providers: [provideZonelessChangeDetection()] }).catch(console.error);
