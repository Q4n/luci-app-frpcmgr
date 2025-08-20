# luci-app-frpcmgr

为了解决frpc多配置的问题. 不知道为啥没有luci-app能很好的解决这个问题, 便用copilot糊了一个来抛砖引玉. 

## 编译环境搭建

本地在ubuntu2204上编译

```
sudo wget -qO /opt/sdk.tar.zst https://downloads.immortalwrt.org/releases/24.10.2/targets/rockchip/armv8/immortalwrt-sdk-24.10.2-rockchip-armv8_gcc-13.3.0_musl.Linux-x86_64.tar.zst

cd /opt
sudo tar --use-compress-program=unzstd -xvf immortalwrt-sdk-24.10.2-rockchip-armv8_gcc-13.3.0_musl.Linux-x86_64.tar.zst

cd /opt/immortalwrt-sdk-24.10.2-rockchip-armv8_gcc-13.3.0_musl.Linux-x86_64
./scripts/feeds update -a
./scripts/feeds install -a
make defconfig

# 解决 po2lmo: command not found
make package/feeds/luci/luci-base/compile V=99

git clone https://github.com/Q4n/luci-app-frpcmgr.git package/luci-app-frpcmgr
make package/luci-app-frpcmgr/clean V=s
make package/luci-app-frpcmgr/compile V=s
```

编译完成后在如下目录
bin/packages/aarch64_generic/base
可以找到 luci-app-frpcmgr_1.0-r20250820_all.ipk

## 原始大纲

frpcmgr powered by Copilot

```
按照如下要求在luci-app-frpcmgr目录下编写openwrt插件luci-app-frpcmgr:
1. /etc/config/frpcmgr/ 目录下存所有的配置文件, 用 config-[name].ini 命名
2. 总的配置文件用 /etc/config/frpcmgr/frpcmgr.ini 命名, 里面存每个[name]的ini是否enable
3. luci的html中可以按照[name] -> ini添加配置文件, 添加时输入的是配置文件的全部内容, 可以增删查改配置文件, 还可以启用或者禁用配置文件.
4. /etc/init.d/frpcmgr 中start时去加载 /etc/config/frpcmgr/frpcmgr.ini, 读取所有enable的配置, 自动拉起frpc进程, 使用frpc -c 去拉起具体的配置. 
```
