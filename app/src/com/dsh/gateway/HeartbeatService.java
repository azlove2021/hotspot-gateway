package com.dsh.gateway;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.app.AlarmManager;
import android.app.PendingIntent;
import android.content.Context;

import java.io.File;
import java.io.FileOutputStream;

/**
 * 前台服务：锁屏/后台时继续写心跳文件，防止守护进程误判 App 已关闭而清空规则。
 * 用户主动划掉 App 时服务一并结束，心跳停止 → 30 分钟后自动恢复默认网络。
 * Doze 兜底：AlarmManager.setAndAllowWhileIdle 每 15 分钟唤醒写一次心跳。
 */
public class HeartbeatService extends Service {

    private static final String CH = "gw_heartbeat";
    private static final int NOTI_ID = 1001;

    private final Handler ui = new Handler(Looper.getMainLooper());
    private File hb;
    private volatile boolean running = false;

    @Override
    public void onCreate() {
        super.onCreate();
        hb = new File(getFilesDir(), "heartbeat");

        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) {
            NotificationChannel ch = new NotificationChannel(CH, "网关运行状态", NotificationManager.IMPORTANCE_MIN);
            ch.setShowBadge(false);
            nm.createNotificationChannel(ch);
        }
        Notification n = new Notification.Builder(this, CH)
                .setContentTitle("热点网关运行中")
                .setContentText("关闭 App 后 30 分钟自动恢复默认网络")
                .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                .setOngoing(true)
                .build();
        startForeground(NOTI_ID, n);

        running = true;
        ui.post(beat);
    }

    private final Runnable beat = new Runnable() {
        @Override
        public void run() {
            if (!running) return;
            try (FileOutputStream o = new FileOutputStream(hb)) {
                o.write(String.valueOf(System.currentTimeMillis()).getBytes());
            } catch (Exception ignored) {
            }
            ui.postDelayed(this, 3000);
        }
    };

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        // Doze 兜底：Handler 在深度休眠时会停，AlarmManager 每 15 分钟把服务唤醒写一次
        try (FileOutputStream o = new FileOutputStream(hb)) {
            o.write(String.valueOf(System.currentTimeMillis()).getBytes());
        } catch (Exception ignored) {
        }
        scheduleAlarm();
        return START_STICKY;
    }

    private PendingIntent alarmIntent() {
        Intent i = new Intent(this, HeartbeatService.class);
        return PendingIntent.getService(this, 1, i,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    private void scheduleAlarm() {
        try {
            AlarmManager am = (AlarmManager) getSystemService(Context.ALARM_SERVICE);
            if (am != null) {
                am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP,
                        System.currentTimeMillis() + 15 * 60 * 1000L, alarmIntent());
            }
        } catch (Exception ignored) {
        }
    }

    @Override
    public void onDestroy() {
        running = false;
        ui.removeCallbacks(beat);
        // 服务销毁 = App 被关掉，取消防卫闹钟，否则会把服务复活、心跳永不停止
        try {
            AlarmManager am = (AlarmManager) getSystemService(Context.ALARM_SERVICE);
            if (am != null) am.cancel(alarmIntent());
        } catch (Exception ignored) {
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
