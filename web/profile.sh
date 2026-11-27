# The web demo's login shell: /root, with minimariadb on PATH.
export PATH="/usr/local/bin:$PATH" PS1='~ # '
cd /root
cat <<'MSG'
minimariadb: MariaDB 11.8 for 386 Linux, running in your browser under h9.
First database creation takes a while. The database is lost on reload.

Try:
  minimariadb app.mariadb "create table notes (body text)"
  minimariadb app.mariadb "insert into notes values ('hello')"
  minimariadb app.mariadb "select * from notes"
  
  minimariadb app.mariadb # interactive shell
  minimariadb             # see all commands

MSG
