import javax.media.Manager;
import javax.media.MediaLocator;
import javax.media.Player;
import javax.tv.xlet.XletContext;

/** 先启动背景，待原盘进入静止画面后再显示菜单。 */
public class StillMenu extends TestMenu {
    private XletContext context;
    private Player player;

    public void initXlet(XletContext context) {
        this.context = context;
    }

    public void startXlet() {
        try {
            player = Manager.createPlayer(new MediaLocator("bd://PLAYLIST:00005"));
            player.start();
            new Thread(this::showButtons).start();
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }

    private void showButtons() {
        try {
            Thread.sleep(2500);
        } catch (InterruptedException e) {
            return;
        }
        super.initXlet(context);
        super.startXlet();
    }
}
