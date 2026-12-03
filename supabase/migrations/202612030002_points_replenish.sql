begin;

create or replace function public.fuera_game(
  p_action text, p_room text default null, p_name text default null,
  p_mode text default null, p_card integer default null,
  p_choice uuid default null, p_round integer default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid := auth.uid();
  v_room text := upper(btrim(p_room));
  v_name text := btrim(p_name);
  r fuera.rooms;
  v_hand integer[];
  v_count integer;
  v_reveal boolean;
begin
  if v_id is null then raise exception 'Abre una sesión de invitado.'; end if;
  if p_action in ('create','join') and (v_name is null or char_length(v_name) not between 1 and 20) then
    raise exception 'El nombre debe tener entre 1 y 20 caracteres.';
  end if;
  if p_action='create' then
    if p_mode is null or p_mode not in ('points','elimination') then raise exception 'Elige un modo.'; end if;
    loop
      v_room := upper(left(replace(gen_random_uuid()::text,'-',''),10));
      insert into fuera.rooms (code,host,mode) values (v_room,v_id,p_mode) on conflict do nothing;
      exit when found;
    end loop;
    insert into fuera.players (room,id,name) values (v_room,v_id,v_name);
  end if;
  select * into r from fuera.rooms where code=v_room for update;
  if not found then raise exception 'No encontramos esa sala.'; end if;
  if not exists (select 1 from fuera.players where room=v_room and id=v_id) then
    if p_action<>'join' or p_action is null then raise exception 'Únete a la sala para jugar.'; end if;
    if r.phase<>'lobby' then raise exception 'La partida ya ha empezado.'; end if;
    if (select count(*) from fuera.players where room=v_room)>=8 then raise exception 'La sala está llena.'; end if;
    if exists (select 1 from fuera.players where room=v_room and lower(name)=lower(v_name)) then
      raise exception 'Ese nombre ya está en uso.';
    end if;
    insert into fuera.players (room,id,name) values (v_room,v_id,v_name);
  end if;

  perform fuera.advance(v_room);
  select * into r from fuera.rooms where code=v_room;
  if p_action in ('start','next') then
    if r.host<>v_id then raise exception 'Solo el anfitrión puede avanzar la partida.'; end if;
    if p_action='start' then
      if r.phase<>'lobby' then raise exception 'La partida ya ha empezado.'; end if;
      if (select count(*) from fuera.players where room=v_room)<2 then raise exception 'Hacen falta al menos dos jugadores.'; end if;
      perform fuera.deal(v_room,id,6) from fuera.players where room=v_room order by joined_at;
    elsif r.phase<>'results' or p_round is distinct from r.round_no then
      raise exception 'La ronda sigue en curso o ya cambió.';
    end if;
    perform fuera.next_round(v_room);
  elsif p_action in ('play','reroll','vote') then
    if p_round is distinct from r.round_no or r.deadline is null or r.deadline<=clock_timestamp()
      or (p_action='vote' and r.phase<>'vote') or (p_action in ('play','reroll') and r.phase<>'pick') then
      raise exception 'La fase de la ronda ya ha cambiado.';
    end if;
    if p_action='vote' then
      if not exists (select 1 from fuera.plays where room=v_room and round_no=r.round_no
          and id=p_choice and player<>v_id) then raise exception 'Elige la carta de otro jugador.'; end if;
      insert into fuera.votes values (v_room,v_id,r.round_no,p_choice) on conflict do nothing;
      if not found then raise exception 'Ya has votado en esta ronda.'; end if;
    else
      if exists (select 1 from fuera.plays where room=v_room and round_no=r.round_no and player=v_id) then
        raise exception 'Ya has jugado una carta en esta ronda.';
      end if;
      if p_action='play' then
        if not exists (select 1 from fuera.hands where room=v_room and player=v_id and card=p_card and not burned) then
          raise exception 'Esa carta no está en tu mano.';
        end if;
        insert into fuera.plays (room,player,round_no,card) values (v_room,v_id,r.round_no,p_card);
        if r.mode='points' then
          delete from fuera.hands where room=v_room and player=v_id and card=p_card;
          -- A card played this round stays unavailable until the next round.
          select array_agg(card) into v_hand from fuera.plays
            where room=v_room and round_no=r.round_no;
          perform fuera.deal(v_room,v_id,1,v_hand);
        end if;
      else
        select array_agg(card),count(*) into v_hand,v_count from fuera.hands
          where room=v_room and player=v_id and not burned;
        if r.mode<>'elimination' or v_count not between 1 and 2 then raise exception 'El cambio se habilita con una o dos cartas.'; end if;
        update fuera.players set rerolls=rerolls-1 where room=v_room and id=v_id and rerolls>0;
        if not found then raise exception 'Ya has usado tus tres cambios.'; end if;
        delete from fuera.hands where room=v_room and player=v_id and not burned;
        perform fuera.deal(v_room,v_id,v_count,v_hand);
      end if;
    end if;
  elsif p_action not in ('state','create','join') or p_action is null then
    raise exception 'Acción desconocida.';
  end if;
  perform fuera.advance(v_room);
  select * into r from fuera.rooms where code=v_room;
  v_reveal := r.phase in ('results','finished');

  return jsonb_build_object(
    'code',r.code,'mode',r.mode,'phase',r.phase,'round',r.round_no,'deadline',r.deadline,
    'serverTime',clock_timestamp(),'host',r.host=v_id,
    'prompt',(select body from fuera.prompts where id=r.prompt),
    'players',(select jsonb_agg(jsonb_build_object(
      'id',p.id,'name',p.name,'mine',p.id=v_id,'host',p.id=r.host,'score',p.score,
      'handSize',(select count(*) from fuera.hands h where h.room=v_room and h.player=p.id and not h.burned)
    ) order by p.joined_at,p.id) from fuera.players p where p.room=v_room),
    'hand',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'body',c.body) order by c.id)
      from fuera.hands h join fuera.cards c on c.id=h.card where h.room=v_room and h.player=v_id and not h.burned),'[]'),
    'rerolls',(select rerolls from fuera.players where room=v_room and id=v_id),
    'played',(select card from fuera.plays where room=v_room and round_no=r.round_no and player=v_id),
    'voted',(select choice from fuera.votes where room=v_room and round_no=r.round_no and voter=v_id),
    'entries',case when r.phase in ('vote','results','finished') then coalesce((
      select jsonb_agg(jsonb_build_object('id',t.id,'body',c.body,'mine',t.player=v_id,
        'author',case when v_reveal then p.name end,'votes',case when v_reveal then t.scored end
      ) order by t.id)
      from fuera.plays t join fuera.cards c on c.id=t.card
      join fuera.players p on p.room=t.room and p.id=t.player
      where t.room=v_room and t.round_no=r.round_no),'[]') else '[]'::jsonb end
  );
end;
$$;

commit;
