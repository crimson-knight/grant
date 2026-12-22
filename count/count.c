/* Counts the balance calls of C SQLite 3.51.0 for the statements of count.cr. */
#include <stdio.h>
#include <string.h>
#include "sqlite3.h"
extern long grant_count[3];
static sqlite3 *db;
static void run(const char *sql){ char *e=0; if(sqlite3_exec(db,sql,0,0,&e)){ fprintf(stderr,"%s: %s\n",sql,e); _Exit(1);} }
static void each(const char *sql,long from,long to,long add){
  sqlite3_stmt *s; if(sqlite3_prepare_v2(db,sql,-1,&s,0)){ fprintf(stderr,"%s\n",sqlite3_errmsg(db)); _Exit(1);}
  for(long n=from;n<=to;n++){ char t[64]; snprintf(t,64,"row %ld with some text",n);
    sqlite3_bind_int64(s,1,n+add); if(sqlite3_bind_parameter_count(s)>1) sqlite3_bind_text(s,2,t,-1,SQLITE_TRANSIENT);
    if(sqlite3_step(s)!=SQLITE_DONE){ fprintf(stderr,"%s\n",sqlite3_errmsg(db)); _Exit(1);} sqlite3_reset(s);} sqlite3_finalize(s); }
int main(void){
  const char *T="CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER UNIQUE, b TEXT)", *P="CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER, b TEXT)", *I="INSERT INTO t VALUES (?1, ?1, ?2)";
  struct { const char *name,*table,*sql; long add; } c[]={{"append, no index",P,I,1000000},{"append, UNIQUE column",T,I,1000000},{"UPDATE of the UNIQUE column",T,"UPDATE t SET a = a + 1000000 WHERE id = ?1",0},{"DELETE by rowid",T,"DELETE FROM t WHERE id = ?1",0}};
  for(int k=0;k<4;k++){ char f[32]; snprintf(f,32,"c%d.db",k); remove(f); sqlite3_open(f,&db); run(c[k].table); run("BEGIN"); each(I,1,6000,0); run("COMMIT"); run("BEGIN");
    each(c[k].sql,1,1000,c[k].add); memset(grant_count,0,sizeof grant_count); each(c[k].sql,1001,6000,c[k].add);
    printf("C\t%s\tnonroot %ld\tquick %ld\tdeeper %ld\n",c[k].name,grant_count[0],grant_count[1],grant_count[2]); run("COMMIT"); sqlite3_close(db);} }
