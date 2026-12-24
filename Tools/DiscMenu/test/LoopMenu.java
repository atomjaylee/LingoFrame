import java.awt.Color;
import java.awt.Graphics;
import javax.media.ControllerEvent;
import javax.media.ControllerListener;
import javax.media.EndOfMediaEvent;
import javax.media.Manager;
import javax.media.MediaLocator;
import javax.media.Player;
import javax.media.Time;

/** 背景播完后跳回开头循环，同时不停绘制动画，也不主动调用 Toolkit.sync。 */
public class LoopMenu extends TestMenu implements ControllerListener {
    private Player player;

    public void startXlet() {
        super.startXlet();
        try {
            player = Manager.createPlayer(new MediaLocator("bd://PLAYLIST:00006"));
            player.addControllerListener(this);
            player.start();
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
        new Thread(this::animate).start();
    }

    public void controllerUpdate(ControllerEvent event) {
        if (!(event instanceof EndOfMediaEvent)) return;
        player.setMediaTime(new Time(0));
        player.start();
    }

    private void animate() {
        try {
            for (int i = 0; ; i++) {
                Graphics g = getGraphics();
                if (g != null) {
                    g.setColor(new Color(i % 256, 128, 255));
                    g.fillRect(0, 0, 20, 20);
                    g.dispose();
                }
                // 间隔短于刷新周期，画面从不静止。
                Thread.sleep(5);
            }
        } catch (InterruptedException e) {
            // 光盘已关闭。
        }
    }
}
