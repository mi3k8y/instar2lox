#!/bin/bash
PDIR=$3
PVERSION=$4
chmod 755 $LBPBIN/$PDIR/worker.pl $LBPBIN/$PDIR/alarmd.pl $LBPBIN/$PDIR/cloudd.pl
chmod 755 $LBHOMEDIR/webfrontend/htmlauth/plugins/$PDIR/index.cgi $LBHOMEDIR/webfrontend/html/plugins/$PDIR/api.cgi
chmod 755 $LBHOMEDIR/system/cron/cron.01min/$PDIR 2>/dev/null || true
chmod 700 $LBPDATA/$PDIR
chmod 755 $LBPBIN/$PDIR/detect/*/i2l-detect 2>/dev/null || true
if [ -f "$LBPCONFIG/$PDIR/instar2lox.json" ]; then chmod 600 $LBPCONFIG/$PDIR/instar2lox.json; fi
rm -f $LBPDATA/$PDIR/alarmd.pid $LBPDATA/$PDIR/cloudd.pid
echo "<OK> instar2lox $PVERSION installed."
exit 0
