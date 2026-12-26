# Paper Reader 数据库课程设计报告

在本目录下用 XeLaTeX 编译两次，第二次用于更新总页数及交叉引用。模板使用 Windows 的宋体、黑体和 Times New Roman。公开版以角色代替姓名，学号留空。

    xelatex main.tex
    xelatex main.tex

运行 python verify.py 可复现第 4.5 节的按页查询与标注去重实验。脚本只使用 Python 3 标准库，在内存中生成模拟数据，不读取应用数据库。SQLite 版本不同，虚拟机指令数可能有差异。
