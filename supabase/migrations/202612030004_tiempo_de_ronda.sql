begin;

create or replace function fuera.next_round(p_room text) returns void language plpgsql set search_path = '' as $$
declare
  v_prompt integer;
  v_capacity integer;
  v_mode text;
begin
  select mode,pick_limit into v_mode,v_capacity from fuera.rooms where code=p_room;
  if v_mode='elimination' then
    select least(v_capacity,coalesce(min(hand_size),1)) into v_capacity from (
      select count(*) as hand_size from fuera.hands
      where room=p_room and not burned group by player
    ) as active_hands;
  end if;
  select id into v_prompt from fuera.prompts c
    where c.pick_count<=v_capacity
      and not exists (select 1 from fuera.used_prompts u where u.room=p_room and u.prompt=c.id)
    order by random() limit 1;
  if v_prompt is null then
    update fuera.rooms set phase='finished', deadline=null where code=p_room;
    return;
  end if;
  insert into fuera.used_prompts values (p_room,v_prompt);
  update fuera.rooms set phase='pick',round_no=round_no+1,prompt=v_prompt,
    deadline=clock_timestamp()+interval '1 minute' where code=p_room;
end;
$$;

create or replace function fuera.advance(p_room text) returns void language plpgsql set search_path = '' as $$
declare
  r fuera.rooms;
  v_eligible integer;
  v_plays integer;
  v_voteable integer;
  v_best integer;
  s record;
begin
  select * into r from fuera.rooms where code=p_room;
  if r.phase not in ('pick','vote') then return; end if;
  select count(distinct player) into v_eligible from fuera.hands where room=p_room and not burned;
  select count(*) into v_plays from fuera.plays where room=p_room and round_no=r.round_no;
  if r.phase='pick' then
    if r.deadline>clock_timestamp() and v_plays<v_eligible then return; end if;
    if v_plays=0 then
      update fuera.rooms set phase='results', deadline=null where code=p_room;
    else
      update fuera.rooms set phase='vote',
        deadline=clock_timestamp()+interval '1 minute'
          + interval '15 seconds' * (select count(*) from fuera.players where room=p_room)
        where code=p_room;
      perform fuera.advance(p_room);
    end if;
    return;
  end if;
  select count(*) into v_voteable from fuera.players p
  where p.room=p_room and exists (
    select 1 from fuera.plays t where t.room=p_room and t.round_no=r.round_no and t.player<>p.id
  );
  if r.deadline>clock_timestamp() and v_voteable>
      (select count(*) from fuera.votes where room=p_room and round_no=r.round_no) then return; end if;

  update fuera.plays t set scored=(select count(*) from fuera.votes v where v.choice=t.id)
    where t.room=p_room and t.round_no=r.round_no;
  if r.mode='elimination' then
    for s in select player,card,second_card,third_card,scored from fuera.plays
      where room=p_room and round_no=r.round_no and scored>0
    loop
      update fuera.hands set burned=true where room=p_room and card in (
        select h.card from fuera.hands h where h.room=p_room and h.player=s.player and not h.burned
        order by array_position(array[s.card,s.second_card,s.third_card],h.card) nulls last,random() limit s.scored
      );
    end loop;
    select count(distinct player) into v_eligible from fuera.hands where room=p_room and not burned;
  else
    select max(scored) into v_best from fuera.plays where room=p_room and round_no=r.round_no;
    update fuera.players p set score=score+1 where p.room=p_room and v_best>0 and exists (
      select 1 from fuera.plays t where t.room=p_room and t.round_no=r.round_no
        and t.player=p.id and t.scored=v_best
    );
  end if;
  update fuera.rooms set phase=case when
    (r.mode='elimination' and v_eligible<=1) or
    (r.mode='points' and exists(select 1 from fuera.players where room=p_room and score>=5))
    then 'finished' else 'results' end,
    deadline=null where code=p_room;
end;
$$;

commit;
