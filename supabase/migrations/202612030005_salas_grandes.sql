begin;

create or replace function public.fuera_game_v2(
  p_action text, p_room text default null, p_name text default null,
  p_mode text default null, p_cards integer[] default null,
  p_choice uuid default null, p_round integer default null, p_multi boolean default true
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_capacity constant integer := 20;
  v_id uuid := auth.uid();
  v_room text := upper(btrim(p_room));
  v_name text := btrim(p_name);
  r fuera.rooms;
  v_hand integer[];
  v_count integer;
  v_reveal boolean;
  v_pick integer;
  v_entries integer;
  v_progress jsonb;
begin
  if v_id is null then raise exception 'Abre una sesión de invitado.'; end if;
  if p_action in ('create','join') and (v_name is null or char_length(v_name) not between 1 and 20) then
    raise exception 'El nombre debe tener entre 1 y 20 caracteres.';
  end if;
  if p_action='create' then
    if p_mode is null or p_mode not in ('points','elimination') then raise exception 'Elige un modo.'; end if;
    loop
      v_room := upper(left(replace(gen_random_uuid()::text,'-',''),10));
      insert into fuera.rooms (code,host,mode,pick_limit) values (v_room,v_id,p_mode,case when p_multi then 3 else 1 end) on conflict do nothing;
      exit when found;
    end loop;
    insert into fuera.players (room,id,name) values (v_room,v_id,v_name);
  end if;
  select * into r from fuera.rooms where code=v_room for update;
  if not found then raise exception 'No encontramos esa sala.'; end if;
  if not exists (select 1 from fuera.players where room=v_room and id=v_id) then
    if p_action<>'join' or p_action is null then raise exception 'Únete a la sala para jugar.'; end if;
    if r.phase<>'lobby' then raise exception 'La partida ya ha empezado.'; end if;
    if (select count(*) from fuera.players where room=v_room)>=v_capacity then raise exception 'La sala está llena.'; end if;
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
        select pick_count into v_pick from fuera.prompts where id=r.prompt;
        if array_ndims(p_cards) is distinct from 1 or array_lower(p_cards,1) is distinct from 1
            or cardinality(p_cards)<>v_pick then
          raise exception 'Elige % cartas para esta ronda.', v_pick;
        end if;
        select count(*) into v_count from fuera.hands
          where room=v_room and player=v_id and card=any(p_cards) and not burned;
        if v_count<>v_pick then
          raise exception 'Elige cartas distintas de tu mano.';
        end if;
        insert into fuera.plays (room,player,round_no,card,second_card,third_card)
          values (v_room,v_id,r.round_no,p_cards[1],p_cards[2],p_cards[3]);
        if r.mode='points' then
          delete from fuera.hands where room=v_room and player=v_id and card=any(p_cards);
          select array_agg(used.card) into v_hand from fuera.plays t
            cross join lateral unnest(array[t.card,t.second_card,t.third_card]) as used(card)
            where t.room=v_room and t.round_no=r.round_no and used.card is not null;
          perform fuera.deal(v_room,v_id,v_pick,v_hand);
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

  if r.phase in ('pick','vote') then
    select count(*) into v_entries from fuera.plays where room=v_room and round_no=r.round_no;
    if r.phase='pick' then
      select jsonb_build_object('received',v_entries,'eligible',count(distinct player)) into v_progress
        from fuera.hands where room=v_room and not burned;
    else
      -- With one entry, only its author cannot vote. With two or more, everyone can vote.
      select jsonb_build_object(
        'received',(select count(*) from fuera.votes where room=v_room and round_no=r.round_no),
        'eligible',count(*)-case when v_entries=1 then 1 else 0 end
      ) into v_progress from fuera.players where room=v_room;
    end if;
  end if;

  return jsonb_build_object(
    'capacity',v_capacity,'progress',v_progress,
    'code',r.code,'mode',r.mode,'phase',r.phase,'round',r.round_no,'deadline',r.deadline,
    'serverTime',clock_timestamp(),'host',r.host=v_id,
    'prompt',(select body from fuera.prompts where id=r.prompt),
    'pickCount',coalesce((select pick_count from fuera.prompts where id=r.prompt),1),
    'players',(select jsonb_agg(jsonb_build_object(
      'id',p.id,'name',p.name,'mine',p.id=v_id,'host',p.id=r.host,'score',p.score,
      'handSize',(select count(*) from fuera.hands h where h.room=v_room and h.player=p.id and not h.burned)
    ) order by p.joined_at,p.id) from fuera.players p where p.room=v_room),
    'hand',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'body',c.body) order by c.id)
      from fuera.hands h join fuera.cards c on c.id=h.card where h.room=v_room and h.player=v_id and not h.burned),'[]'),
    'rerolls',(select rerolls from fuera.players where room=v_room and id=v_id),
    'played',(select card from fuera.plays where room=v_room and round_no=r.round_no and player=v_id),
    'playedCards',coalesce((select array_remove(array[card,second_card,third_card],null)
      from fuera.plays where room=v_room and round_no=r.round_no and player=v_id),'{}'::integer[]),
    'voted',(select choice from fuera.votes where room=v_room and round_no=r.round_no and voter=v_id),
    'entries',case when r.phase in ('vote','results','finished') then coalesce((
      select jsonb_agg(jsonb_build_object('id',t.id,'body',concat_ws(' / ',c.body,c2.body,c3.body),
        'answers',array_remove(array[c.body,c2.body,c3.body],null),'mine',t.player=v_id,
        'author',case when v_reveal then p.name end,'votes',case when v_reveal then t.scored end
      ) order by t.id)
      from fuera.plays t join fuera.cards c on c.id=t.card
      left join fuera.cards c2 on c2.id=t.second_card
      left join fuera.cards c3 on c3.id=t.third_card
      join fuera.players p on p.room=t.room and p.id=t.player
      where t.room=v_room and t.round_no=r.round_no),'[]') else '[]'::jsonb end
  );
end;
$$;

insert into fuera.cards (body) values
  ('Un burofax redactado en el grupo de memes'),
  ('La última patata brava custodiada por un notario'),
  ('Un turrón de verano por suscripción'),
  ('Un flan que sale en el parte meteorológico'),
  ('Un bocadillo de tortilla con sillita de bebé'),
  ('Una pizza cortada por un arquitecto municipal'),
  ('Un churro que exige vacaciones en agosto'),
  ('Un gazpacho del que nadie admite ser el autor'),
  ('Una lasaña con derecho de admisión'),
  ('Un roscón con el regalo de boda de otra familia'),
  ('Una freidora de aire que se cree un horno de leña'),
  ('Una beca para estudiar el menú del día'),
  ('La persona que contesta a todos en el correo de despedida'),
  ('Una comisión para decidir en qué comisión se decide'),
  ('Tu dentista de jurado en una batalla de gallos'),
  ('Un feriante que lleva la contabilidad en servilletas'),
  ('El vocal de la comunidad que imprime las capturas'),
  ('Una directora de colegio con silbato en el aeropuerto'),
  ('Un vendedor de colchones retransmitiendo la siesta'),
  ('Un repartidor que conoce todos los secretos del barrio'),
  ('Una abuela que usa el mando de la tele como micrófono'),
  ('Un alcalde que hace la declaración de la renta en directo'),
  ('La asesora de imagen de un espantapájaros'),
  ('Un árbitro que reparte tarjetas en la cola del baño'),
  ('Un repartidor de butano que canta las paradas del metro'),
  ('El buzón de sugerencias de una cueva'),
  ('Un despertador que pide permiso para sonar'),
  ('Una maleta que solo se cierra con un aval'),
  ('La camiseta de las fiestas con tu cara en el reverso'),
  ('Un mando universal que solo cambia de tema'),
  ('Un abanico con garantía hasta el próximo verano'),
  ('Un recogedor que siempre pide hablar con tu encargado'),
  ('Un cajero que te pregunta si has comido'),
  ('Una cinta de casete con el acta de la reunión'),
  ('Un vale por la mitad de una sombrilla'),
  ('Un auricular izquierdo que se muda a Portugal'),
  ('El asiento de un autobús reservado para las dudas'),
  ('Un Cercanías que anuncia el retraso con una jota'),
  ('La ruta panorámica del camión de la basura'),
  ('Un semáforo que solo se pone en verde si le haces un cumplido'),
  ('Una aplicación para recordar por qué has entrado en la cocina'),
  ('Un festival que tiene el baño en otro municipio'),
  ('Un musical sobre la letra pequeña del seguro'),
  ('Una final de karaoke juzgada por los vecinos de arriba'),
  ('El discurso de agradecimiento del ascensor nuevo'),
  ('El premio nacional al mejor audio de quince minutos'),
  ('Una procesión que cobra por adelantamiento'),
  ('Un cupón para decir «te lo dije» dos veces')
on conflict (body) do nothing;

commit;
