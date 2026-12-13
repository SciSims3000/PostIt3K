"""Regression checks. No arguments runs the extracted CHECK in memory only.
--local OWNER_UUID MEMBER_UUID also requires psycopg 3 and a disposable, already
migrated Supabase instance at 127.0.0.1:54322 with two synthetic Auth users.
Never run the local suite against a tunnel. No Auth rows are created or removed.
"""
import json
import re
import sqlite3
import sys
from pathlib import Path
from uuid import UUID, uuid4


def require(result, label):
    if not result:
        raise AssertionError(label)


def offline():
    path = Path(__file__).resolve().parents[1] / "migrations" / "20261213000000_postit3k_v020_phase1.sql"
    sql = path.read_text()
    rule = re.search(r"constraint questions_reveal_final check \(\s+(.+?)\s+\),", sql)[1]
    # Exercise the portable CHECK itself. SQLite cannot model PostgreSQL ACLs or locks.
    db = sqlite3.connect(":memory:")
    db.execute(f"""create table q (display_mode text not null, submission_status text not null,
                   revealed_at text, check ({rule}))""")
    db.execute("insert into q values ('hidden','open',null)")
    db.execute("update q set submission_status='closed', display_mode='live', revealed_at='now'")
    for mode in ("live", "hidden", "moderated"):
        for state in ("open", "closed"):
            try:
                db.execute("update q set display_mode=?, submission_status=?", (mode, state))
            except sqlite3.IntegrityError:
                require((mode, state) != ("live", "closed"), "valid reveal rejected")
            else:
                require((mode, state) == ("live", "closed"), "invalid revealed state accepted")
    db.close()
    print("PASS: six direct updates against the extracted reveal CHECK in SQLite memory")


def local(owner, member):
    import psycopg
    def connect():
        conn = psycopg.connect(host="127.0.0.1", hostaddr="127.0.0.1", port=54322,
                               dbname="postgres", user="postgres", autocommit=True, connect_timeout=4)
        conn.execute("set statement_timeout='4s'")
        conn.execute("set lock_timeout='300ms'")
        return conn

    def scalar(c, sql, args=()):
        return c.execute(sql, args).fetchone()[0]

    def role(c, who):
        claims = json.dumps(dict(sub=str(who), role="authenticated", is_anonymous=(who == member)))
        c.execute("set local role authenticated")
        c.execute("select set_config('request.jwt.claims',%s,true)", (claims,))

    def denied(c, code, sql, args):
        try:
            with c.transaction():
                c.execute(sql, args)
        except psycopg.Error as exc:
            if exc.sqlstate != code:
                raise
        else:
            raise AssertionError(f"Expected {code}: {sql}")

    with connect() as admin, connect() as a, connect() as b:
        require(scalar(admin,"select count(*) from auth.users where (id=%s and not is_anonymous) or (id=%s and is_anonymous)",(owner,member)) == 2,
                "Two dedicated test identities required")
        require(not scalar(admin, """select exists(select from postit3k_private.facilitators where user_id=%s)
             or exists(select from postit3k_private.rate_limits where user_id in (%s,%s))
             or exists(select from public.participants where user_id=%s)
             or exists(select from public.rooms where facilitator_id=%s)""",(owner,owner,member,member,owner)),
                "Use fresh synthetic identities")
        room = None
        try:
            with admin.transaction():
                admin.execute("insert into postit3k_private.facilitators(user_id) values(%s)",(owner,))
                role(admin,owner)
                result = scalar(admin,"select public.create_room('Synthetic transition check')")
                room = UUID(result["id"])
                q = scalar(admin,"""insert into public.questions(room_id,question_text,display_mode,submission_status)
                    values(%s,'Synthetic prompt','hidden','open') returning id""",(room,))
                admin.execute("update public.rooms set active_question_id=%s where id=%s",(q,room))
            with b.transaction():
                role(b,member)
                require("participant_id" in scalar(b,"select public.join_room(%s)",(result["joining_code"],)), "join")
            submit = "select public.submit_response(%s,%s,%s,'Synthetic answer')"
            args = (room,q,uuid4())
            reveal = "select public.reveal_responses(%s,%s)"
            close_room = "update public.rooms set status='closed' where id=%s"
            close_q = "update public.questions set submission_status='closed' where id=%s"
            delete_q = "delete from public.questions where id=%s"
            moderate = "update public.notes set moderation_status='approved' where id=%s"
            with b.transaction():
                role(b,member)
                receipt = scalar(b,submit,args)
                note = UUID(receipt["note_id"])
                require(scalar(b,submit,args)==receipt,"immediate replay")
                require(scalar(b,reveal,(room,q)).get("error")=="forbidden","participant reveal")
                require(b.execute(close_q,(q,)).rowcount==0,"participant closed question")
                require(b.execute(moderate,(note,)).rowcount==0,"participant moderation")
                with a.transaction():
                    role(a,owner)
                    for stmt,params in [(close_room,(room,)),(close_q,(q,)),(delete_q,(q,)),(reveal,(room,q))]:
                        denied(a,"55P03",stmt,params)
            with a.transaction():
                role(a,owner)
                denied(a,"23514",moderate,(note,))
                denied(a,"42501","update public.questions set display_mode='live' where id=%s",(q,))
                denied(a,"23514","update public.rooms set expires_at=created_at+interval '9000 hours' where id=%s",(room,))
                require(a.execute("update public.notes set moderation_status='rejected' where id=%s",(note,)).rowcount==1,"reject")
                with b.transaction():
                    role(b,owner)
                    denied(b,"55P03",reveal,(room,q))
            with a.transaction():
                role(a,owner)
                require(scalar(a,reveal,(room,q))=={"revealed":0},"reveal changed rejected note")
                with b.transaction():
                    role(b,owner)
                    denied(b,"55P03",moderate,(note,))
                denied(a,"23514","update public.questions set submission_status='open' where id=%s",(q,))
                denied(a,"42501","update public.questions set revealed_at=null, submission_status='open' where id=%s",(q,))
                denied(a,"23514","update public.questions set question_text='replacement' where id=%s",(q,))
                require(scalar(a,"select moderation_status from public.notes where id=%s",(note,))=="rejected","rejection lost")
                require(scalar(a,reveal,(room,q)).get("error")=="question_unavailable","second reveal")
            with b.transaction():
                role(b,member)
                for _ in range(29):
                    require(scalar(b,submit,args)==receipt,"receipt lost")
                require(scalar(b,submit,args).get("error")=="rate_limited","receipt budget")
            with a.transaction():
                role(a,owner)
                require(a.execute(delete_q,(q,)).rowcount==1,"delete")
                require(scalar(a,"select active_question_id from public.rooms where id=%s",(room,)) is None,"active FK")
                require(a.execute(close_room,(room,)).rowcount==1,"close room")
                require(a.execute("update public.rooms set status='open' where id=%s",(room,)).rowcount==0,"room reopened")
            print("PASS: local PostgreSQL direct writes, receipts, RLS and two-session lock tests")
        finally:
            with admin.transaction():
                if room:
                    admin.execute("delete from public.rooms where id=%s and facilitator_id=%s",(room,owner))
                admin.execute("delete from postit3k_private.rate_limits where user_id in (%s,%s)",(owner,member))
                admin.execute("delete from postit3k_private.facilitators where user_id=%s",(owner,))


if __name__ == "__main__":
    offline()
    if len(sys.argv)>1:
        if len(sys.argv)!=4 or sys.argv[1]!="--local":
            sys.exit("Usage: check_transitions.py [--local OWNER_UUID MEMBER_UUID]")
        local(UUID(sys.argv[2]),UUID(sys.argv[3]))