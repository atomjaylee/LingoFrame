import java.awt.Color;
import java.awt.Component;
import java.awt.Graphics;
import java.awt.event.KeyEvent;
import java.awt.event.KeyListener;
import javax.tv.xlet.Xlet;
import javax.tv.xlet.XletContext;
import org.bluray.system.RegisterAccess;
import org.havi.ui.HScene;
import org.havi.ui.HSceneFactory;

/** 测试盘的 Java 菜单：画一个红色方块，按确认键变成绿色。 */
public class TestMenu extends Component implements Xlet, KeyListener {
    private HScene scene;
    private Color color = Color.red;

    public void initXlet(XletContext context) {
        scene = HSceneFactory.getInstance().getDefaultHScene();
        scene.setBounds(0, 0, 1920, 1080);
        setBounds(100, 100, 200, 100);
        scene.add(this);
        scene.addKeyListener(this);
        addKeyListener(this);
    }

    public void startXlet() {
        scene.setVisible(true);
        requestFocus();
        repaint();
    }

    public void pauseXlet() {}
    public void destroyXlet(boolean unconditional) {}

    public void paint(Graphics g) {
        g.setColor(color);
        g.fillRect(0, 0, 200, 100);
    }

    public void keyPressed(KeyEvent event) {
        if (event.getKeyCode() != KeyEvent.VK_ENTER) return;
        // 模拟只在菜单内暂存设置的光盘，不触发新的播放列表。
        RegisterAccess registers = RegisterAccess.getInstance();
        registers.setGPR(512, 4);
        registers.setGPR(520, 4);
        registers.setGPR(516, 8);
        registers.setGPR(515, 1);
        registers.setGPR(522, 8);
        registers.setGPR(521, 1);
        color = Color.green;
        repaint();
    }

    public void keyReleased(KeyEvent event) {}
    public void keyTyped(KeyEvent event) {}
}
