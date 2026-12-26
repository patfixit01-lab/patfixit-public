<#
.SYNOPSIS
    Gracefully powers off PoE devices (Raspberry Pi etc.) over SSH and shows when the cable can be pulled.

.DESCRIPTION
    SAFE is shown only when ALL of these are true:
      1. The device was answering ping before the shutdown.
      2. It accepted the power-off command over SSH.
      3. It then missed several pings in a row.
      4. An extra settle time has passed. The network stops BEFORE the SD card
         is unmounted, so lost ping alone does not mean safe.
    Your gateway is pinged as a reference. If your own PC loses network, the
    countdown resets instead of showing a false SAFE.

    Credentials are kept in memory only. They are never written to disk or logged.

.PARAMETER SettleSeconds
    Extra wait after ping stops. Default 30.
.PARAMETER MissesRequired
    Lost pings in a row before the settle countdown starts. Default 5.
.PARAMETER SlowSeconds
    Warn if the device still answers after this long. Default 180.

.PARAMETER ConfigFile
    Your own devices. Default: devices.local.json next to this script.

.NOTES
    Your own devices: devices.local.json next to this script (see devices.example.json).
    Exit codes: 0 = normal, 1 = not Windows, 2 = could not start.
    Data: %LOCALAPPDATA%\PoE-SafeShutdown (devices-v3.csv, shutdown.log)
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'SlowSeconds', Justification = 'Used inside the functions below')]
[CmdletBinding()]
param(
    [ValidateRange(10, 600)][int]$SettleSeconds = 30,
    [ValidateRange(3, 60)][int]$MissesRequired = 5,
    [ValidateRange(30, 1800)][int]$SlowSeconds = 180,
    [string]$ConfigFile = (Join-Path $PSScriptRoot 'devices.local.json')
)

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------------ Startup
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { Write-Error 'This tool needs Windows.' -ErrorAction Continue; exit 1 }
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$Title = 'PoE Safe Shutdown'
$splash = $null
trap {
    if ($splash) { $splash.Close() }
    $null = [Windows.MessageBox]::Show("Could not start:`n`n$($_.Exception.Message)`nLine $($_.InvocationInfo.ScriptLineNumber)", $Title, 'OK', 'Error')
    exit 2
}
# Loading takes a few seconds. Without this it looks as if nothing happened.
$splash = New-Object Windows.Window -Property @{ Title = 'PatFixIt Console'; Width = 340; Height = 110; WindowStartupLocation = 'CenterScreen'; WindowStyle = 'None'; ResizeMode = 'NoResize'; Topmost = $true }
$splash.Content = New-Object Windows.Controls.TextBlock -Property @{ Text = "Starting $Title..."; FontSize = 18; HorizontalAlignment = 'Center'; VerticalAlignment = 'Center' }
$splash.Show()
$splash.Dispatcher.Invoke([action] {}, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
Import-Module (Join-Path $PSScriptRoot 'PatFixIt.Core\PatFixIt.Core.psd1')

# A mistake in the config file is reported, but must not stop the app.
$StarterDevices = @(); $ConfigProblem = ''
try { $StarterDevices = @(Import-DeviceConfig $ConfigFile) } catch { $ConfigProblem = $_.Exception.Message }
$Presets = Get-CommandPreset

$DataDir = Join-Path $env:LOCALAPPDATA 'PoE-SafeShutdown'
$null = New-Item -ItemType Directory -Path $DataDir -Force
$DeviceFile = Join-Path $DataDir 'devices-v3.csv'
$OldFile = Join-Path $DataDir 'devices-v2.csv'
$LogFile = Join-Path $DataDir 'shutdown.log'

$script:Devices = New-Object System.Collections.ArrayList
$script:Queue = New-Object System.Collections.Queue
$script:Job = $null
$script:ScanJob = $null
$script:InstallJob = $null
$script:CmdJobs = New-Object System.Collections.ArrayList
$script:RunArmed = $null
$script:RunArmedText = ''
$script:HealthJobs = New-Object System.Collections.ArrayList
$script:NextHealth = [datetime]::MaxValue
$script:BulkArmed = $null
$script:BulkTargets = @()
$script:RunTargets = @()
$script:NoticeUntil = [datetime]::MinValue
$script:HaveSsh = [bool](Get-Module -ListAvailable -Name Posh-SSH)

$network = Get-LocalNetwork
$gateways = $network.Gateways; $prefix = $network.Prefix
# Something else must answer on a device's own network before its silence means anything (Test-ReferenceUp).
$script:Refs = @($gateways | ForEach-Object { [pscustomobject]@{ IP = $_; LastReplyAt = $null; Ping = [Net.NetworkInformation.Ping]::new(); Task = $null } })

# ---------------------------------------------------------------------- GUI
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PoE Safe Shutdown" Width="1180" Height="820" MinWidth="760" MinHeight="560"
        WindowStartupLocation="CenterScreen" Background="{DynamicResource Bg}" Foreground="{DynamicResource Text}"
        FontFamily="Segoe UI" FontSize="14" UseLayoutRounding="True">
  <Window.Resources>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Width" Value="12"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Border Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb"><Border Margin="3" CornerRadius="3" Background="{DynamicResource Thumb}"/></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
              </Track>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/><Setter Property="Height" Value="12"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Border Background="Transparent">
                  <Track x:Name="PART_Track">
                    <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb"><Border Margin="3" CornerRadius="3" Background="{DynamicResource Thumb}"/></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
                  </Track>
                </Border>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Background" Value="{DynamicResource Panel}"/>
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Line}"/>
      <Setter Property="Height" Value="38"/>
      <Setter Property="Padding" Value="14,0"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="8">
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.82"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Focus}"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{DynamicResource Accent}"/><Setter Property="Foreground" Value="White"/><Setter Property="BorderBrush" Value="{DynamicResource Accent}"/>
    </Style>
    <Style x:Key="BtnDanger" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{DynamicResource Danger}"/><Setter Property="Foreground" Value="White"/><Setter Property="BorderBrush" Value="{DynamicResource Danger}"/>
    </Style>
    <Style x:Key="Tab" TargetType="RadioButton">
      <Setter Property="Foreground" Value="{DynamicResource Dim}"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,24,0"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="B" Background="Transparent" BorderThickness="0,0,0,3" BorderBrush="Transparent" Padding="2,8">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="{DynamicResource Text}"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Line}"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Focus}"/><Setter Property="Foreground" Value="{DynamicResource Text}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Input" TargetType="Control">
      <Setter Property="Height" Value="38"/>
      <Setter Property="Background" Value="{DynamicResource Field}"/>
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Line}"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Control">
            <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="8">
              <ScrollViewer x:Name="PART_ContentHost" Margin="9,0" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocusWithin" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Focus}"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Lbl" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12"/><Setter Property="Foreground" Value="{DynamicResource Dim}"/><Setter Property="Margin" Value="1,0,0,5"/>
    </Style>
    <Style x:Key="Tick" TargetType="CheckBox">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Border Background="Transparent" Padding="6">
              <Border x:Name="B" Width="24" Height="24" CornerRadius="6" BorderThickness="2" BorderBrush="{DynamicResource Dim}" Background="Transparent">
                <Path x:Name="M" Data="M 4,10 L 8.5,14.5 L 16,5.5" Stroke="White" StrokeThickness="2.6" Visibility="Collapsed"/>
              </Border>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Focus}"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="B" Property="Background" Value="{DynamicResource Accent}"/>
                <Setter TargetName="B" Property="BorderBrush" Value="{DynamicResource Accent}"/>
                <Setter TargetName="M" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Pick" TargetType="ComboBox">
      <Setter Property="IsEditable" Value="True"/>
      <Setter Property="Height" Value="36"/>
      <Setter Property="ItemContainerStyle">
        <Setter.Value>
          <Style TargetType="ComboBoxItem">
            <Setter Property="Foreground" Value="{DynamicResource Text}"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="ComboBoxItem">
                  <Border x:Name="B" CornerRadius="6" Padding="10,7" Background="Transparent"><ContentPresenter/></Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{DynamicResource SelBg}"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
        </Setter.Value>
      </Setter>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBox">
            <Grid>
              <Border Background="{DynamicResource Field}" BorderBrush="{DynamicResource Line}" BorderThickness="1" CornerRadius="8"/>
              <TextBox x:Name="PART_EditableTextBox" Margin="8,0,28,0" BorderThickness="0" VerticalAlignment="Center"
                       Foreground="{DynamicResource Text}" CaretBrush="{DynamicResource Text}" FocusVisualStyle="{x:Null}">
                <TextBox.Template>
                  <ControlTemplate TargetType="TextBox"><ScrollViewer x:Name="PART_ContentHost" Background="Transparent"/></ControlTemplate>
                </TextBox.Template>
              </TextBox>
              <ToggleButton Width="28" HorizontalAlignment="Right" Focusable="False" Cursor="Hand" ClickMode="Press"
                            IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton">
                    <Border Background="Transparent">
                      <Path Data="M 0,0 L 4.5,4.5 L 9,0" Stroke="{DynamicResource Dim}" StrokeThickness="1.8" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <Popup x:Name="PART_Popup" AllowsTransparency="True" Placement="Bottom" Focusable="False"
                     IsOpen="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <Border Background="{DynamicResource Panel}" BorderBrush="{DynamicResource Line}" BorderThickness="1" CornerRadius="8" Padding="4" Margin="0,3,0,0"
                        MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
                  <ScrollViewer MaxHeight="{TemplateBinding MaxDropDownHeight}" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer>
                </Border>
              </Popup>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="MenuRow" TargetType="ListBoxItem">
      <Setter Property="Foreground" Value="{DynamicResource Text}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="B" CornerRadius="7" Padding="11,8" Margin="0,0,0,2" Background="Transparent"><ContentPresenter/></Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{DynamicResource Track}"/></Trigger>
              <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{DynamicResource SelBg}"/><Setter Property="FontWeight" Value="SemiBold"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Term" TargetType="TextBox">
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="FontFamily" Value="Consolas"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Foreground" Value="#DCE5F2"/>
      <Setter Property="VerticalScrollBarVisibility" Value="Auto"/>
      <Setter Property="HorizontalScrollBarVisibility" Value="Auto"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border Background="{DynamicResource Console}" BorderBrush="{DynamicResource Line}" BorderThickness="1" CornerRadius="10" Padding="10">
              <ScrollViewer x:Name="PART_ContentHost"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Grid Margin="24,16,24,18">
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>

    <DockPanel>
      <Button x:Name="Theme" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Light mode" Height="34" Margin="10,0,0,0"/>
      <Border x:Name="RefPill" DockPanel.Dock="Right" CornerRadius="17" Background="{DynamicResource Track}" Padding="14,0" Height="34">
        <TextBlock x:Name="RefText" FontSize="13" VerticalAlignment="Center" Text="Checking network..."/>
      </Border>
      <TextBlock Text="PoE Safe Shutdown" FontSize="24" FontWeight="SemiBold" VerticalAlignment="Center"/>
    </DockPanel>

    <Border Grid.Row="1" BorderBrush="{DynamicResource Line}" BorderThickness="0,0,0,1" Margin="0,10,0,10">
      <DockPanel LastChildFill="False">
        <RadioButton x:Name="TabDevices" Style="{StaticResource Tab}" Content="Devices" IsChecked="True" VerticalAlignment="Bottom"/>
        <RadioButton x:Name="TabCommands" Style="{StaticResource Tab}" Content="SSH commands" VerticalAlignment="Bottom"/>
        <RadioButton x:Name="TabLog" Style="{StaticResource Tab}" Content="Activity" VerticalAlignment="Bottom"/>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" Margin="0,0,0,8">
          <TextBlock Text="SSH password" Foreground="{DynamicResource Dim}" VerticalAlignment="Center" Margin="0,0,10,0"/>
          <PasswordBox x:Name="Pass" Style="{StaticResource Input}" CaretBrush="{DynamicResource Text}" Width="230" ToolTip="Kept in memory only, never saved"/>
        </StackPanel>
      </DockPanel>
    </Border>

    <Grid Grid.Row="2" MinHeight="52"><Border x:Name="Notice" VerticalAlignment="Top" Background="{DynamicResource WarnBg}" BorderBrush="{DynamicResource Warn}" BorderThickness="1" CornerRadius="10" Padding="14,9" Margin="0,0,0,12" Visibility="Collapsed">
      <DockPanel>
        <Button x:Name="Install" DockPanel.Dock="Right" Style="{StaticResource Primary}" Content="Install now" Height="32" Visibility="Collapsed"/>
        <TextBlock x:Name="NoticeText" TextWrapping="Wrap" VerticalAlignment="Center" FontWeight="SemiBold"/>
      </DockPanel>
    </Border></Grid>

    <Grid x:Name="PageDevices" Grid.Row="3">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <DockPanel LastChildFill="False" Margin="0,0,0,12">
        <Button x:Name="PickPis" Style="{StaticResource Btn}" Content="Select all Pis" Margin="0,0,8,0"/>
        <Button x:Name="PickNone" Style="{StaticResource Btn}" Content="Clear" Margin="0,0,8,0"/>
        <Button x:Name="MyPis" Style="{StaticResource Btn}" Content="My Pis" ToolTip="Put your own devices from devices.local.json back in the list"/>
        <Button x:Name="ShowAdd" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Add manually"/>
        <Button x:Name="Scan" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Scan network" Width="130" Margin="0,0,8,0"/>
        <TextBox x:Name="Net" DockPanel.Dock="Right" Style="{StaticResource Input}" CaretBrush="{DynamicResource Text}" Width="112" Margin="0,0,8,0" ToolTip="Network to scan, for example 192.0.2"/>
        <Button x:Name="Health" DockPanel.Dock="Right" Style="{StaticResource Primary}" Content="Check health" Width="130" Margin="0,0,24,0" ToolTip="Read temperature, load, memory, disk and power warnings"/>
      </DockPanel>
      <Border x:Name="AddRow" Grid.Row="1" Background="{DynamicResource Panel}" BorderBrush="{DynamicResource Line}" BorderThickness="1" CornerRadius="12" Padding="16,12" Margin="0,0,0,12" Visibility="Collapsed">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/><ColumnDefinition Width="*"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <StackPanel Margin="0,0,12,0"><TextBlock Style="{StaticResource Lbl}" Text="Name"/><TextBox x:Name="AddName" Style="{StaticResource Input}" CaretBrush="{DynamicResource Text}"/></StackPanel>
          <StackPanel Grid.Column="1" Margin="0,0,12,0"><TextBlock Style="{StaticResource Lbl}" Text="IP address"/><TextBox x:Name="AddIP" Style="{StaticResource Input}" CaretBrush="{DynamicResource Text}"/></StackPanel>
          <StackPanel Grid.Column="2" Margin="0,0,12,0"><TextBlock Style="{StaticResource Lbl}" Text="SSH user"/><TextBox x:Name="AddUser" Style="{StaticResource Input}" CaretBrush="{DynamicResource Text}"/></StackPanel>
          <StackPanel Grid.Column="3" Orientation="Horizontal" VerticalAlignment="Bottom" Margin="0,0,12,0">
            <CheckBox x:Name="AddWin" Style="{StaticResource Tick}"/><TextBlock Text="Windows PC" VerticalAlignment="Center"/>
          </StackPanel>
          <Button x:Name="Add" Grid.Column="4" Style="{StaticResource Primary}" Content="Add" VerticalAlignment="Bottom"/>
        </Grid>
      </Border>
      <ScrollViewer Grid.Row="2" Focusable="False" VerticalScrollBarVisibility="Auto" Margin="0,0,-12,0">
        <Grid>
        <StackPanel x:Name="Empty" VerticalAlignment="Top" HorizontalAlignment="Center" Margin="0,90,0,0" Visibility="Collapsed">
          <TextBlock Text="No devices in the list" FontSize="20" FontWeight="SemiBold" HorizontalAlignment="Center"/>
          <TextBlock Text="Put your own Pis back, or scan the network to find devices with SSH." Foreground="{DynamicResource Dim}" Margin="0,6,0,18" HorizontalAlignment="Center"/>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Center">
            <Button x:Name="EmptyPis" Style="{StaticResource Primary}" Content="Add my Pis" Width="150" Margin="0,0,10,0"/>
            <Button x:Name="EmptyScan" Style="{StaticResource Btn}" Content="Scan network" Width="150"/>
          </StackPanel>
        </StackPanel>
        <UniformGrid x:Name="Cards" Columns="2" VerticalAlignment="Top"/>
        </Grid>
      </ScrollViewer>
      <DockPanel Grid.Row="3" Margin="0,10,0,0">
        <Button x:Name="Bulk" DockPanel.Dock="Right" Style="{StaticResource BtnDanger}" Content="Power off selected" Height="46" MinWidth="250" FontSize="15.5"/>
        <TextBlock x:Name="Summary" VerticalAlignment="Center" Foreground="{DynamicResource Dim}" TextWrapping="Wrap"/>
      </DockPanel>
    </Grid>

    <Grid x:Name="PageCommands" Grid.Row="3" Visibility="Collapsed">
      <Grid.ColumnDefinitions><ColumnDefinition Width="250"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <Border Background="{DynamicResource Panel}" BorderBrush="{DynamicResource Line}" BorderThickness="1" CornerRadius="12" Padding="8" Margin="0,0,16,0">
        <ListBox x:Name="Preset" Background="Transparent" BorderThickness="0" ItemContainerStyle="{StaticResource MenuRow}" ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
      </Border>
      <Grid Grid.Column="1">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
        <DockPanel>
          <Button x:Name="Term" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Open in terminal"/>
          <Button x:Name="Run" DockPanel.Dock="Right" Style="{StaticResource Primary}" Content="Run" MinWidth="120" Margin="8,0,8,0"/>
          <TextBox x:Name="Cmd" Style="{StaticResource Input}" CaretBrush="{DynamicResource Text}" FontFamily="Consolas" ToolTip="Pick a command on the left or type your own, then press Enter"/>
        </DockPanel>
        <DockPanel Grid.Row="1" Margin="2,10,0,10">
          <Button x:Name="Copy" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Copy output" Height="32"/>
          <TextBlock x:Name="Targets" Foreground="{DynamicResource Dim}" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
        </DockPanel>
        <TextBox x:Name="Out" Grid.Row="2" Style="{StaticResource Term}"/>
      </Grid>
    </Grid>

    <Grid x:Name="PageLog" Grid.Row="3" Visibility="Collapsed">
      <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <TextBox x:Name="Log" Style="{StaticResource Term}"/>
      <Button x:Name="OpenLog" Grid.Row="1" Style="{StaticResource Btn}" Content="Open log folder" HorizontalAlignment="Right" Margin="0,10,0,0"/>
    </Grid>
  </Grid>
</Window>
'@

$cardXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Background="{DynamicResource Panel}" BorderBrush="{DynamicResource Line}" BorderThickness="2" CornerRadius="14" Padding="14,12,14,14" Margin="0,0,12,12">
  <StackPanel>
    <DockPanel>
      <CheckBox x:Name="Tick" Style="{DynamicResource Tick}" VerticalAlignment="Center" Margin="-4,0,6,0"/>
      <Button x:Name="Del" DockPanel.Dock="Right" Style="{DynamicResource Btn}" Content="&#215;" Height="30" Padding="9,0" Margin="8,0,0,0" ToolTip="Remove from list"/>
      <Border x:Name="Pill" DockPanel.Dock="Right" CornerRadius="15" Height="30" Padding="12,0" Background="{DynamicResource Track}" VerticalAlignment="Center">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Ellipse x:Name="Dot" Width="9" Height="9" Margin="0,1,7,0" Fill="{DynamicResource Dim}"/>
          <TextBlock x:Name="State" FontSize="13" FontWeight="SemiBold" Text="Checking..."/>
        </StackPanel>
      </Border>
      <StackPanel x:Name="Info" Background="Transparent" Cursor="Hand">
        <TextBlock x:Name="Name" FontSize="18" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
        <TextBlock x:Name="Sub" FontSize="12.5" Foreground="{DynamicResource Dim}" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
    </DockPanel>
    <Grid Height="38" Margin="2,8,0,8">
      <TextBlock x:Name="Detail" FontSize="13" Foreground="{DynamicResource Dim}" TextWrapping="Wrap" TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
      <Grid x:Name="Bar" Height="6" VerticalAlignment="Bottom" Visibility="Collapsed">
        <Border CornerRadius="3" Background="{DynamicResource Track}"/>
        <Grid><Grid.ColumnDefinitions><ColumnDefinition x:Name="BarA" Width="0*"/><ColumnDefinition x:Name="BarB" Width="100*"/></Grid.ColumnDefinitions><Border CornerRadius="3" Background="{DynamicResource Warn}"/></Grid>
      </Grid>
    </Grid>
    <Grid Margin="2,0,2,14">
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" Margin="0,0,7,0">
          <DockPanel><TextBlock x:Name="Temp" DockPanel.Dock="Right" FontSize="13" FontWeight="SemiBold" Text="--"/><TextBlock Text="Temp" FontSize="12.5" Foreground="{DynamicResource Dim}"/></DockPanel>
          <Grid Height="5" Margin="0,5,0,0"><Border CornerRadius="2.5" Background="{DynamicResource Track}"/>
            <Grid><Grid.ColumnDefinitions><ColumnDefinition x:Name="TempA" Width="0*"/><ColumnDefinition x:Name="TempB" Width="100*"/></Grid.ColumnDefinitions><Border x:Name="TempBar" CornerRadius="2.5" Background="{DynamicResource Good}"/></Grid></Grid>
        </StackPanel>
        <StackPanel Grid.Column="1" Margin="7,0,7,0">
          <DockPanel><TextBlock x:Name="Cpu" DockPanel.Dock="Right" FontSize="13" FontWeight="SemiBold" Text="--"/><TextBlock Text="Load" FontSize="12.5" Foreground="{DynamicResource Dim}"/></DockPanel>
          <Grid Height="5" Margin="0,5,0,0"><Border CornerRadius="2.5" Background="{DynamicResource Track}"/>
            <Grid><Grid.ColumnDefinitions><ColumnDefinition x:Name="CpuA" Width="0*"/><ColumnDefinition x:Name="CpuB" Width="100*"/></Grid.ColumnDefinitions><Border x:Name="CpuBar" CornerRadius="2.5" Background="{DynamicResource Good}"/></Grid></Grid>
        </StackPanel>
        <StackPanel Grid.Column="2" Margin="7,0,7,0">
          <DockPanel><TextBlock x:Name="Mem" DockPanel.Dock="Right" FontSize="13" FontWeight="SemiBold" Text="--"/><TextBlock Text="Memory" FontSize="12.5" Foreground="{DynamicResource Dim}"/></DockPanel>
          <Grid Height="5" Margin="0,5,0,0"><Border CornerRadius="2.5" Background="{DynamicResource Track}"/>
            <Grid><Grid.ColumnDefinitions><ColumnDefinition x:Name="MemA" Width="0*"/><ColumnDefinition x:Name="MemB" Width="100*"/></Grid.ColumnDefinitions><Border x:Name="MemBar" CornerRadius="2.5" Background="{DynamicResource Good}"/></Grid></Grid>
        </StackPanel>
        <StackPanel Grid.Column="3" Margin="7,0,0,0">
          <DockPanel><TextBlock x:Name="Disk" DockPanel.Dock="Right" FontSize="13" FontWeight="SemiBold" Text="--"/><TextBlock Text="Disk" FontSize="12.5" Foreground="{DynamicResource Dim}"/></DockPanel>
          <Grid Height="5" Margin="0,5,0,0"><Border CornerRadius="2.5" Background="{DynamicResource Track}"/>
            <Grid><Grid.ColumnDefinitions><ColumnDefinition x:Name="DiskA" Width="0*"/><ColumnDefinition x:Name="DiskB" Width="100*"/></Grid.ColumnDefinitions><Border x:Name="DiskBar" CornerRadius="2.5" Background="{DynamicResource Good}"/></Grid></Grid>
        </StackPanel>
    </Grid>
    <DockPanel>
      <Button x:Name="Off" DockPanel.Dock="Right" Style="{DynamicResource BtnDanger}" Content="Power off" Width="108" Padding="4,0" Height="36"/>
      <Button x:Name="Reboot" DockPanel.Dock="Right" Style="{DynamicResource Btn}" Content="Reboot" Width="88" Padding="4,0" Height="36" Margin="6,0,6,0"/>
      <Button x:Name="Ping" DockPanel.Dock="Right" Style="{DynamicResource Btn}" Content="Ping" Height="36" Padding="12,0" ToolTip="Open a live ping window"/>
      <Button x:Name="Ssh" DockPanel.Dock="Right" Style="{DynamicResource Btn}" Content="SSH" Height="36" Padding="12,0" Margin="8,0,6,0" ToolTip="Open an SSH terminal"/>
      <ComboBox x:Name="User" Style="{DynamicResource Pick}" ToolTip="SSH user for this device"/>
    </DockPanel>
  </StackPanel>
</Border>
'@

function Read-Xaml { param([string]$Text) [Windows.Markup.XamlReader]::Parse($Text) }
$window = Read-Xaml $xaml
$ui = @{}
foreach ($n in 'Theme', 'RefPill', 'RefText', 'TabDevices', 'TabCommands', 'TabLog', 'PageDevices', 'PageCommands', 'PageLog', 'Pass', 'Net', 'Scan', 'Health',
    'ShowAdd', 'AddRow', 'AddName', 'AddIP', 'AddUser', 'AddWin', 'Add', 'Notice', 'NoticeText', 'Install', 'Cards', 'Bulk', 'PickPis', 'PickNone', 'MyPis', 'Empty', 'EmptyPis', 'EmptyScan', 'Summary',
    'Log', 'OpenLog', 'Preset', 'Cmd', 'Run', 'Term', 'Copy', 'Targets', 'Out') { $ui[$n] = $window.FindName($n) }
$ui.Net.Text = $prefix
foreach ($k in $Presets.Keys) { $null = $ui.Preset.Items.Add($k) }
$window.Height = [Math]::Min($window.Height, [Windows.SystemParameters]::WorkArea.Height)
$window.Width = [Math]::Min($window.Width, [Windows.SystemParameters]::WorkArea.Width)
$window.TaskbarItemInfo = New-Object Windows.Shell.TaskbarItemInfo

# Colors: name = dark, light
$Palette = @{
    Bg = '#0F141C', '#F3F5F9'; Panel = '#18202B', '#FFFFFF'; Field = '#111823', '#FFFFFF'; Line = '#2D394A', '#D5DCE7'; Track = '#263142', '#E6EBF2'; Thumb = '#46556B', '#B9C3D2'
    Text = '#E8EDF5', '#1B2433'; Dim = '#9DABBF', '#5A667A'; Accent = '#2F6FE0', '#1D5FD1'; Focus = '#5B95F5', '#1D5FD1'; SelBg = '#182B4B', '#EAF1FF'
    Danger = '#C62F39', '#C62F39'; DangerDeep = '#7E1520', '#7E1520'; Console = '#0A0F16', '#141B26'
    Good = '#3CCB83', '#157F44'; GoodBg = '#12372A', '#DDF5E6'; Warn = '#F2A743', '#9A5A08'; WarnBg = '#3A2B14', '#FFF1D8'; Bad = '#F5757D', '#B9252F'; BadBg = '#401C21', '#FDE7E8'
}
$ThemeFile = Join-Path $DataDir 'theme.txt'
$script:Dark = -not ((Test-Path $ThemeFile) -and (Get-Content $ThemeFile -TotalCount 1) -eq 'light')

function Set-Theme {
    $i = if ($script:Dark) { 0 } else { 1 }
    $conv = New-Object Windows.Media.BrushConverter
    foreach ($k in $Palette.Keys) { $window.Resources[$k] = $conv.ConvertFromString($Palette[$k][$i]) }
    $ui.Theme.Content = if ($script:Dark) { 'Light mode' } else { 'Dark mode' }
    Set-TitleBar
}

# Dark title bar on Windows 10 2004 and later. Cosmetic only, so failures are ignored.
function Set-TitleBar {
    try {
        $h = (New-Object Windows.Interop.WindowInteropHelper($window)).Handle
        if ($h -eq [IntPtr]::Zero) { return }
        if (-not ('PoeSafe.Dwm' -as [type])) {
            Add-Type -Namespace PoeSafe -Name Dwm -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr h, int a, ref int v, int s);'
        }
        $v = [int]$script:Dark
        $null = [PoeSafe.Dwm]::DwmSetWindowAttribute($h, 20, [ref]$v, 4)
    } catch { $null = $_ }
}

$ColorProperty = @{
    Background = [Windows.Controls.Border]::BackgroundProperty; BorderBrush = [Windows.Controls.Border]::BorderBrushProperty
    Foreground = [Windows.Controls.TextBlock]::ForegroundProperty; Fill = [Windows.Shapes.Shape]::FillProperty
}
function Set-Color { param($Element, [string]$Property, [string]$Name) $Element.SetResourceReference($ColorProperty[$Property], $Name) }

function Write-Log {
    param([string]$Text)
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f [datetime]::Now, (ConvertTo-LogText $Text)
    $ui.Log.AppendText($line + "`r`n"); $ui.Log.ScrollToEnd()
    try { Add-Content -Path $LogFile -Value $line } catch { $null = $_ }
}

function Show-Notice {
    param([string]$Text, [int]$Seconds = 10, [switch]$OfferInstall, [switch]$Good)
    $ui.NoticeText.Text = $Text
    $ui.Install.Visibility = if ($OfferInstall) { 'Visible' } else { 'Collapsed' }
    Set-Color $ui.Notice Background $(if ($Good) { 'GoodBg' } else { 'WarnBg' })
    Set-Color $ui.Notice BorderBrush $(if ($Good) { 'Good' } else { 'Warn' })
    $ui.Notice.Visibility = 'Visible'
    $script:NoticeUntil = if ($OfferInstall) { [datetime]::MaxValue } else { [datetime]::Now.AddSeconds($Seconds) }
}

# A 'safe to unplug' banner must not outlive the state it describes.
function Hide-SafeNotice { if ($ui.NoticeText.Text -like 'Done. Safe to unplug*') { $ui.Notice.Visibility = 'Collapsed' } }

# Any change to the selection takes back a first click that waits for its confirmation.
function Reset-Armed { $script:BulkArmed = $null; $script:RunArmed = $null }

# Runs a handler so that an error is reported instead of closing the window.
function Invoke-Safe { param([scriptblock]$Do)
    try { & $Do } catch { Write-Log "Internal error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"; Show-Notice "Error: $($_.Exception.Message)" }
}

# Devices may have different passwords. Once a login works, it is kept in memory for that device
# until the app closes, and is used again even if the password box changes.
function Get-Login { param($D)
    $user = $D.UI.User.Text.Trim()
    if (-not $user) { return $null }
    if ($D.Login -and $D.Login.UserName -ceq $user) { return $D.Login }
    if (-not $ui.Pass.SecurePassword.Length) { return $null }
    New-Object Management.Automation.PSCredential($user, $ui.Pass.SecurePassword.Copy())
}

function Save-Login { param($D, $Login, $Worked, [string]$Message)
    if ($Worked) { $D.Login = $Login }
    elseif ($Message -match 'Permission denied') { $D.Login = $null }
}

# True when every device has a user and a password to try. Otherwise says what is missing.
function Test-Logins { param([object[]]$Targets)
    $noUser = @($Targets | Where-Object { -not $_.UI.User.Text.Trim() })
    if ($noUser.Count) { Show-Notice "Choose an SSH user for: $(($noUser | ForEach-Object Name) -join ', ')"; return $false }
    $noPass = @($Targets | Where-Object { -not (Get-Login $_) })
    if ($noPass.Count) { Show-Notice "Type the SSH password for: $(($noPass | ForEach-Object Name) -join ', ')"; $null = $ui.Pass.Focus(); return $false }
    $true
}

function Get-Ticked { @($script:Devices | Where-Object { $_.UI.Tick.IsChecked }) }

function Save-Devices {
    $keep = @($script:Devices | Where-Object { $_.Keep })
    if ($keep.Count) { $keep | Select-Object Name, IP, OS, @{ n = 'User'; e = { $_.UI.User.Text } }, IsPi | Export-Csv -Path $DeviceFile -NoTypeInformation }
    else { Set-Content -Path $DeviceFile -Value '"Name","IP","OS","User","IsPi"' }
}

# Every known user name is offered in every device's drop-down.
function Update-UserChoices {
    $names = New-Object System.Collections.ArrayList
    foreach ($n in @($script:Devices | ForEach-Object { $_.UI.User.Text }) + @($script:Devices | Where-Object Keep | ForEach-Object { $_.Name.ToLower() }) + 'pi', 'root') {
        if ($n -and $n -notmatch '^[\d.]+$' -and -not $names.Contains($n)) { $null = $names.Add($n) }
    }
    foreach ($d in $script:Devices) {
        $text = $d.UI.User.Text
        if ((@($d.UI.User.Items) -join '|') -cne ($names -join '|')) {
            $d.UI.User.Items.Clear()
            foreach ($n in $names) { $null = $d.UI.User.Items.Add($n) }
            $d.UI.User.Text = $text
        }
    }
}

function Add-Device {
    param([string]$Name, [string]$IP, [string]$OS = 'Linux', [string]$User = '', [bool]$IsPi, [bool]$Keep)
    $d = $script:Devices | Where-Object { $_.IP -eq $IP } | Select-Object -First 1
    if ($d) { if ($IsPi) { $d.IsPi = $true }; if ($Keep) { $d.Keep = $true }; return }
    $own = $StarterDevices | Where-Object { $_.IP -eq $IP } | Select-Object -First 1
    if ($own) {
        $IsPi = $true; $Keep = $true
        if (-not $Name -or $Name -eq $IP) { $Name = $own.Name }
        if (-not $User -or $User -eq 'pi') { $User = $own.User }
    }
    if (-not $Name) { $Name = $IP }
    if ($OS -notin 'Linux', 'Windows') { $OS = 'Linux' }
    $d = New-Device -Name $Name -IP $IP -OS $OS
    $d.Ping = [Net.NetworkInformation.Ping]::new()
    $card = Read-Xaml $cardXaml
    $parts = @{ Card = $card }
    foreach ($n in 'Tick', 'Info', 'Name', 'Sub', 'User', 'Dot', 'Pill', 'State', 'Detail', 'Bar', 'Ping', 'Ssh', 'Reboot', 'Off', 'Del') { $parts[$n] = $card.FindName($n); $parts[$n].Tag = $d }
    foreach ($n in 'BarA', 'BarB') { $parts[$n] = $card.FindName($n) }
    foreach ($n in 'Temp', 'Cpu', 'Mem', 'Disk') { foreach ($x in '', 'A', 'B', 'Bar') { $parts["$n$x"] = $card.FindName("$n$x") } }
    $d | Add-Member -NotePropertyMembers @{ UI = $parts; IsPi = $IsPi; Keep = $Keep; ArmedAt = $null; ArmedFor = ''; Credential = $null; Health = $null; HealthError = ''; Login = $null; RemoveAt = $null }
    [Windows.Automation.AutomationProperties]::SetName($parts.Tick, "Select $Name")
    [Windows.Automation.AutomationProperties]::SetName($parts.Off, "Power off $Name")
    [Windows.Automation.AutomationProperties]::SetName($parts.Reboot, "Reboot $Name")
    $parts.Name.Text = $Name
    $parts.User.Text = $User
    $parts.Tick.Add_Click({ $s = $this; Invoke-Safe { $s.Tag.Keep = $true; Reset-Armed; Save-Devices; Update-View } })
    $parts.Info.Add_MouseLeftButtonUp({ $s = $this; Invoke-Safe {
        $t = $s.Tag.UI.Tick
        if ($t.IsEnabled) { $t.IsChecked = -not $t.IsChecked; $s.Tag.Keep = $true; Reset-Armed; Save-Devices; Update-View }
    } })
    $parts.User.Add_LostKeyboardFocus({ Invoke-Safe { Save-Devices } })
    $parts.Ping.Add_Click({ $s = $this; Invoke-Safe { Start-Process -FilePath 'ping.exe' -ArgumentList '-t', $s.Tag.IP } })
    $parts.Ssh.Add_Click({ $s = $this; Invoke-Safe { Open-Terminal $s.Tag '' } })
    $parts.Off.Add_Click({ $s = $this; Invoke-Safe { Invoke-DeviceClick $s.Tag 'poweroff' } })
    $parts.Reboot.Add_Click({ $s = $this; Invoke-Safe { Invoke-DeviceClick $s.Tag 'reboot' } })
    $parts.Del.Add_Click({ $s = $this; Invoke-Safe {
        $t = $s.Tag
        if (-not $t.RemoveAt) { $t.RemoveAt = Get-MonotonicSeconds; Update-View; return }
        if (-not (Test-Confirm $t.RemoveAt)) { return }
        $ui.Cards.Children.Remove($t.UI.Card); $script:Devices.Remove($t); Reset-Armed
        if ($t.Phase -eq 'Safe') { Hide-SafeNotice }
        Write-Log "$($t.Name) [$($t.IP)]: removed from the list"
        Save-Devices; Update-View
    } })
    $null = $script:Devices.Add($d)
    $null = $ui.Cards.Children.Add($card)
}

# ---------------------------------------------------------- Power-off request
function Start-PowerOff {
    param([object[]]$Targets, [string]$Action = 'poweroff')
    if (-not $script:HaveSsh) { Show-Notice 'The Posh-SSH module is needed before anything can be powered off.' -OfferInstall; return }
    if (-not (Test-Logins $Targets)) { return }
    foreach ($d in $Targets) {
        $d.Credential = Get-Login $d
        $d.Keep = $true
        $d.UI.Tick.IsChecked = $false
        $d.Action = $Action
        Set-Phase $d 'Queued'
        $script:Queue.Enqueue($d)
    }
    $ui.Notice.Visibility = 'Collapsed'
    Save-Devices
}

function Invoke-DeviceClick { param($D, [string]$Action)
    if (-not (Test-CanPowerOff $D)) { return }
    if (-not $D.ArmedAt -or $D.ArmedFor -ne $Action) { $D.ArmedAt = Get-MonotonicSeconds; $D.ArmedFor = $Action }
    elseif (Test-Confirm $D.ArmedAt) { $D.ArmedAt = $null; Start-PowerOff @($D) $Action }
    Update-View
}

# The first click fixes the list. The second click can only make it shorter, when a device went away.
function Invoke-BulkClick {
    if (-not $script:BulkArmed) {
        $script:BulkTargets = @(Get-Ticked | Where-Object { Test-CanPowerOff $_ })
        if ($script:BulkTargets.Count) { $script:BulkArmed = Get-MonotonicSeconds }
    }
    elseif (Test-Confirm $script:BulkArmed) {
        $script:BulkArmed = $null
        $t = @($script:BulkTargets | Where-Object { Test-CanPowerOff $_ })
        if ($t.Count) { Start-PowerOff $t }
    }
    Update-View
}

# --------------------------------------------------------------- SSH control
# Opens a real terminal. ssh.exe asks for the password itself.
function Open-Terminal { param($D, [string]$Command)
    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) { Show-Notice 'ssh.exe was not found. Add the Windows optional feature "OpenSSH Client".'; return }
    $user = $D.UI.User.Text.Trim()
    if (-not (Test-SshUser $user)) { Show-Notice "Choose a valid SSH user for $($D.Name)."; return }
    # Passed through the environment, so nothing in the command is parsed by Windows.
    $env:POE_TARGET = "$user@$($D.IP)"
    $run = 'ssh.exe $env:POE_TARGET'
    if ($Command) {
        $env:POE_COMMAND = ($Command + '; exec "$SHELL" -l') -replace '"', '\"'
        $run = 'ssh.exe -t $env:POE_TARGET $env:POE_COMMAND'
    }
    Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile', '-NoExit', '-Command', $run
    $D.Keep = $true
    Write-Log "$($D.Name) [$($D.IP)]: opened SSH terminal as $user"
}

function Get-CommandTargets {
    $t = @(Get-Ticked | Where-Object { Test-CanPowerOff $_ })
    if (-not $t.Count) { Show-Notice 'Tick at least one online device first.' }
    $t
}

function Invoke-RunClick { param([switch]$Terminal)
    $cmd = $ui.Cmd.Text.Trim()
    if (-not $cmd) { Show-Notice 'Pick a command or type one first.'; return }
    if (Test-PowersOff $cmd) { Show-Notice 'Use the red Power off button for this, so you can see when it is safe to unplug.'; return }
    $t = @(Get-CommandTargets)
    if (-not $t.Count) { return }
    if (Test-ChangesDevice $cmd) {
        if (-not $script:RunArmed -or $script:RunArmedText -cne $cmd) { $script:RunArmed = Get-MonotonicSeconds; $script:RunArmedText = $cmd; $script:RunTargets = $t; Update-View; return }
        if (-not (Test-Confirm $script:RunArmed)) { return }
        $t = @($script:RunTargets | Where-Object { Test-CanPowerOff $_ })
        if (-not $t.Count) { $script:RunArmed = $null; Update-View; return }
    }
    $script:RunArmed = $null
    if ($Terminal -or (Test-NeedsTerminal $cmd)) { foreach ($d in $t) { Open-Terminal $d $cmd }; Update-View; return }
    if (-not $script:HaveSsh) { Show-Notice 'The Posh-SSH module is needed first.' -OfferInstall; return }
    if (-not (Test-Logins $t)) { return }
    $ui.Out.Clear()
    foreach ($d in $t) {
        $cred = Get-Login $d
        $job = Start-CommandJob $d.IP $cred $cmd
        $job.Device = $d
        $job.Login = $cred
        $null = $script:CmdJobs.Add($job)
        Write-Log "$($d.Name) [$($d.IP)]: run: $(Get-CommandLabel $cmd)"
    }
    Update-View
}

function Receive-CommandOutput {
    foreach ($job in @($script:CmdJobs | Where-Object { $_.Handle.IsCompleted })) {
        $script:CmdJobs.Remove($job)
        try { $res = @($job.PS.EndInvoke($job.Handle))[-1] } catch { $res = [pscustomobject]@{ Text = "Error: $($_.Exception.Message)"; Exit = -1 } }
        $job.PS.Dispose()
        Save-Login $job.Device $job.Login $res.LoggedIn ([string]$res.Text)
        $text = [string]$res.Text
        if ($text.Length -gt 60000) { $text = $text.Substring(0, 60000) + "`n(output cut)" }
        $ui.Out.AppendText("=== $($job.Device.Name)  $($job.Device.IP) ===`r`n" + ($text -replace "`r?`n", "`r`n").TrimEnd() + "`r`n`r`n")
    }
}

# ------------------------------------------------------------ Health checks

function Start-HealthCheck { param([object[]]$Targets)
    foreach ($d in $Targets) {
        $cred = Get-Login $d
        $job = Start-CommandJob $d.IP $cred (Get-HealthCommand)
        $job.Device = $d
        $job.Login = $cred
        $null = $script:HealthJobs.Add($job)
    }
    $script:NextHealth = [datetime]::Now.AddSeconds(60)
}

function Invoke-HealthClick {
    if (-not $script:HaveSsh) { Show-Notice 'The Posh-SSH module is needed first.' -OfferInstall; return }
    $t = @($script:Devices | Where-Object { (Test-CanPowerOff $_) -and $_.OS -ne 'Windows' })
    if (-not $t.Count) { Show-Notice 'No device in the list is online. Add your Pis or scan the network first.'; return }
    # Only your own ticked or Pi devices, so the password is not sent to every machine a scan finds.
    $pick = @($t | Where-Object { $_.UI.Tick.IsChecked })
    $t = if ($pick.Count) { $pick } else { @($t | Where-Object { $_.IsPi -and $_.Keep }) }
    if (-not @($t).Count) { Show-Notice 'Tick the devices you want to check.'; return }
    if (-not (Test-Logins $t)) { return }
    foreach ($d in $t) { $d.HealthError = '' }
    Start-HealthCheck $t
    Update-View
}

function Receive-Health {
    foreach ($job in @($script:HealthJobs | Where-Object { $_.Handle.IsCompleted })) {
        $script:HealthJobs.Remove($job)
        $d = $job.Device
        try { $res = @($job.PS.EndInvoke($job.Handle))[-1] } catch { $res = [pscustomobject]@{ Text = "Error: $($_.Exception.Message)" } }
        $job.PS.Dispose()
        Save-Login $d $job.Login $res.LoggedIn ([string]$res.Text)
        $h = ConvertFrom-HealthText ([string]$res.Text)
        if ($h) {
            if ($h.Power -and (-not $d.Health -or $d.Health.Power -ne $h.Power)) { Write-Log "$($d.Name) [$($d.IP)]: $($h.Power)" }
            $d.Health = $h; $d.HealthError = ''; Update-Health $d
        }
        else { $d.HealthError = if ($res.Text -match 'Permission denied') { "wrong password for user '$($job.Login.UserName)'" } else { (([string]$res.Text) -replace '^Error: ', '').Trim() }; Write-Log "$($d.Name) [$($d.IP)]: health check failed: $($d.HealthError)" }
    }
    # Repeats only where the last check worked, so a wrong password is never retried on its own.
    if ([datetime]::Now -ge $script:NextHealth -and -not $script:HealthJobs.Count) {
        $t = @($script:Devices | Where-Object { $_.Health -and -not $_.HealthError -and $_.Phase -eq 'Idle' -and $_.LastReply -and $_.Login -and (Get-Login $_) -eq $_.Login })
        if ($t.Count) { Start-HealthCheck $t }
    }
}

# ------------------------------------------------------------------ Drawing
function Set-Split { param($A, $B, [double]$Percent)
    $p = [Math]::Max(0, [Math]::Min(100, $Percent))
    $A.Width = New-Object Windows.GridLength($p, 'Star')
    $B.Width = New-Object Windows.GridLength((100 - $p), 'Star')
}

function Set-Metric { param($U, [string]$Key, $Value, [string]$Text, [double]$Warn, [double]$Bad)
    $U[$Key].Text = $Text
    Set-Split $U["${Key}A"] $U["${Key}B"] $(if ($null -eq $Value) { 0 } else { $Value })
    Set-Color $U["${Key}Bar"] Background $(if ($Value -ge $Bad) { 'Bad' } elseif ($Value -ge $Warn) { 'Warn' } else { 'Good' })
}

function Update-Health { param($D)
    $h = $D.Health
    if (-not $h) { return }
    Set-Metric $D.UI Temp $h.Temp $(if ($null -ne $h.Temp) { "$($h.Temp) C" } else { '--' }) 70 80
    Set-Metric $D.UI Cpu $h.Cpu $(if ($null -ne $h.Cpu) { "$($h.Cpu)%" } else { '--' }) 70 100
    Set-Metric $D.UI Mem $h.Mem $(if ($null -ne $h.Mem) { "$($h.Mem)%" } else { '--' }) 80 92
    Set-Metric $D.UI Disk $h.Disk $(if ($null -ne $h.Disk) { "$($h.Disk)%" } else { '--' }) 80 92
}

function Update-Card { param($D)
    $u = $D.UI
    $sec = [int]((Get-MonotonicSeconds) - $D.PhaseStart)
    $state = ''; $detail = ''; $tone = 'Dim'; $pill = 'Track'; $bg = 'Panel'; $edge = 'Line'; $bar = -1; $detailTone = 'Dim'
    switch ($D.Phase) {
        'Idle' {
            if ($null -eq $D.LastReply) { $state = 'Checking...' }
            elseif ($D.LastReply) {
                $state = "Online  $($D.LastMs) ms"; $tone = 'Good'; $pill = 'GoodBg'
                $detail = 'Running. Shut it down before you unplug it.'
                if ($D.Health) {
                    $detail = "Up $($D.Health.Up)"
                    if ($D.Health.Power) { $detail = "$($D.Health.Power)  $detail"; $detailTone = 'Warn' }
                }
                if ($D.HealthError) { $detail = "Health check: $($D.HealthError)"; $detailTone = 'Warn' }
            }
            else { $state = 'No ping reply'; $detail = 'Not verified as safe to unplug.' }
        }
        'Queued' { $state = 'Waiting its turn'; $tone = 'Warn'; $pill = 'WarnBg'; $detail = 'Do not unplug.' }
        'Sending' { $state = 'Connecting'; $tone = 'Warn'; $pill = 'WarnBg'; $detail = 'Sending the command. Do not unplug.' }
        'ShuttingDown' {
            if (-not $D.CanVerify) { $state = 'Cannot verify'; $tone = 'Bad'; $pill = 'BadBg'; $edge = 'Bad'; $detail = 'Nothing else on its network answers this PC, so silence proves nothing. Check the device yourself.' }
            elseif ($sec -ge $SlowSeconds) { $state = "Still up after $sec s"; $tone = 'Bad'; $pill = 'BadBg'; $edge = 'Bad'; $detail = 'Check the device. Do not unplug.' }
            else { $state = "Shutting down  $sec s"; $tone = 'Warn'; $pill = 'WarnBg'; $edge = 'Warn'; $detail = 'Do not unplug.' }
        }
        'Settling' {
            $state = "Wait  $([Math]::Max(0, $SettleSeconds - $sec)) s"; $tone = 'Warn'; $pill = 'WarnBg'; $edge = 'Warn'
            $detail = 'Finishing disk writes. Do not unplug yet.'; $bar = 100 * $sec / $SettleSeconds
        }
        'Rebooting' {
            $state = "Rebooting  $sec s"; $tone = 'Warn'; $pill = 'WarnBg'; $edge = 'Warn'
            $detail = if ($D.WentDown) { 'Offline, waiting for it to come back. Do not unplug.' } else { 'Shutting services down. Do not unplug.' }
        }
        'Unconfirmed' { $state = 'Not confirmed'; $tone = 'Bad'; $pill = 'BadBg'; $edge = 'Bad'; $detail = 'The command was sent, but the device did not confirm it. Check it yourself before you unplug it.'; $detailTone = 'Text' }
        'Safe' { $state = 'SAFE TO UNPLUG'; $tone = 'Good'; $pill = 'GoodBg'; $bg = 'GoodBg'; $edge = 'Good'; $detail = 'It accepted the power-off and went quiet. Strong evidence, but ping cannot see the disk.'; $detailTone = 'Text' }
        'Failed' { $state = "$(if ($D.Action -eq 'reboot') { 'Reboot' } else { 'Power-off' }) failed"; $tone = 'Bad'; $pill = 'BadBg'; $edge = 'Bad'; $detail = $D.Detail; $detailTone = 'Text' }
    }
    $can = Test-CanPowerOff $D
    $busy = Test-DeviceBusy $D
    if ($D.ArmedAt -and (-not $can -or ((Get-MonotonicSeconds) - $D.ArmedAt) -gt 5)) { $D.ArmedAt = $null }
    if (-not $can -and $u.Tick.IsChecked -and $D.Phase -ne 'Idle') { $u.Tick.IsChecked = $false }
    if ($u.Tick.IsChecked) { $edge = 'Focus'; $bg = 'SelBg' }
    $armOff = $D.ArmedAt -and $D.ArmedFor -eq 'poweroff'
    $armBoot = $D.ArmedAt -and $D.ArmedFor -eq 'reboot'
    $u.State.Text = $state
    Set-Color $u.State Foreground $(if ($tone -eq 'Dim') { 'Text' } else { $tone })
    Set-Color $u.Dot Fill $tone
    Set-Color $u.Pill Background $pill
    $u.Detail.Text = $detail
    $u.Detail.ToolTip = if ($detail) { $detail } else { $null }
    Set-Color $u.Detail Foreground $detailTone
    Set-Color $u.Card Background $bg
    Set-Color $u.Card BorderBrush $edge
    $u.Bar.Visibility = if ($bar -ge 0) { 'Visible' } else { 'Collapsed' }
    $u.Detail.VerticalAlignment = if ($bar -ge 0) { 'Top' } else { 'Center' }
    if ($bar -ge 0) { Set-Split $u.BarA $u.BarB $bar }
    $model = if ($D.Health -and $D.Health.Model) { $D.Health.Model } elseif ($D.IsPi) { 'Raspberry Pi' } elseif ($D.OS -eq 'Windows') { 'Windows' } else { '' }
    $u.Sub.Text = $D.IP + $(if ($model) { "   $model" } else { '' })
    $u.Tick.IsEnabled = $can -or $u.Tick.IsChecked
    $u.Off.IsEnabled = $can
    $u.Reboot.IsEnabled = $can
    $u.Off.Content = if ($armOff) { 'Confirm?' } else { 'Power off' }
    Set-Color $u.Off Background $(if ($armOff) { 'DangerDeep' } else { 'Danger' })
    $u.Reboot.Content = if ($armBoot) { 'Confirm?' } else { 'Reboot' }
    Set-Color $u.Reboot Background $(if ($armBoot) { 'WarnBg' } else { 'Panel' })
    $u.User.IsEnabled = -not $busy
    $u.Del.IsEnabled = -not $busy
    if ($D.RemoveAt -and ((Get-MonotonicSeconds) - $D.RemoveAt) -gt 4) { $D.RemoveAt = $null }
    $u.Del.Content = if ($D.RemoveAt) { 'Remove?' } else { [string][char]0xD7 }
    Set-Color $u.Del Foreground $(if ($D.RemoveAt) { 'Bad' } else { 'Text' })
}

function Update-View {
    foreach ($d in $script:Devices) { Update-Card $d }
    $sel = @($(if ($script:RunArmed) { $script:RunTargets } else { Get-Ticked }) | Where-Object { Test-CanPowerOff $_ })
    $n = $sel.Count
    $bulk = @($(if ($script:BulkArmed) { $script:BulkTargets } else { Get-Ticked }) | Where-Object { Test-CanPowerOff $_ })
    $b = $bulk.Count
    if ($script:BulkArmed -and (-not $b -or ((Get-MonotonicSeconds) - $script:BulkArmed) -gt 5)) { $script:BulkArmed = $null }
    $ui.Bulk.IsEnabled = $b -gt 0
    $ui.Bulk.ToolTip = if ($b) { ($bulk | ForEach-Object { "$($_.Name)  $($_.IP)" }) -join "`n" } else { $null }
    $ui.Bulk.Content = if ($script:BulkArmed) { "Confirm: power off $b now?" } elseif ($b) { "Power off $b selected" } else { 'Power off selected' }
    Set-Color $ui.Bulk Background $(if ($script:BulkArmed) { 'DangerDeep' } else { 'Danger' })
    if ($script:RunArmed -and ((Get-MonotonicSeconds) - $script:RunArmed) -gt 5) { $script:RunArmed = $null }
    $ui.Run.IsEnabled = $script:CmdJobs.Count -eq 0
    $ui.Run.Content = if ($script:CmdJobs.Count) { 'Running...' } elseif ($script:RunArmed) { "Confirm on $($n)?" } elseif ($n) { "Run on $n" } else { 'Run' }
    Set-Color $ui.Run Background $(if ($script:RunArmed) { 'DangerDeep' } else { 'Accent' })
    $ui.Targets.Text = if ($n) { "Runs on: $(($sel | ForEach-Object Name) -join ', ')" } else { 'No device selected. Tick devices on the Devices tab.' }
    $ui.Health.IsEnabled = $script:HealthJobs.Count -eq 0
    $ui.Health.Content = if ($script:HealthJobs.Count) { 'Checking...' } else { 'Check health' }

    $ui.Empty.Visibility = if ($script:Devices.Count) { 'Collapsed' } else { 'Visible' }
    $on = @($script:Devices | Where-Object { $_.LastReply }).Count
    $safe = @($script:Devices | Where-Object { $_.Phase -eq 'Safe' }).Count
    $busy = @($script:Devices | Where-Object { Test-DeviceBusy $_ }).Count
    $ui.Summary.Text = "$on of $($script:Devices.Count) online" + $(if ($busy) { ", $busy in progress" } else { '' }) + $(if ($safe) { ", $safe safe to unplug" } else { '' })
    $window.TaskbarItemInfo.ProgressState = if ($busy) { 'Indeterminate' } elseif ($safe) { 'Normal' } else { 'None' }
    $window.TaskbarItemInfo.ProgressValue = 1
    if ([datetime]::Now -gt $script:NoticeUntil) { $ui.Notice.Visibility = 'Collapsed' }
}

# --------------------------------------------------------------- 1 s engine
function Invoke-Tick {
    $now = Get-MonotonicSeconds
    # Gateways
    foreach ($r in $script:Refs) {
        if ($r.Task -and $r.Task.IsCompleted) {
            if ($r.Task.Status -eq 'RanToCompletion' -and $r.Task.Result.Status -eq 'Success') { $r.LastReplyAt = $now }
            $r.Task = $null
        }
        if (-not $r.Task) { $r.Task = $r.Ping.SendPingAsync($r.IP, 900) }
    }
    $up = @($script:Refs | Where-Object { $null -ne $_.LastReplyAt -and $now - $_.LastReplyAt -le 4 })
    $seen = @($script:Refs | Where-Object { $null -ne $_.LastReplyAt })
    $names = ($script:Refs | ForEach-Object IP) -join ', '
    $ui.RefText.Text = if ($up.Count) { "Network OK  ($(($up | ForEach-Object IP) -join ', '))" } elseif ($seen.Count) { "This PC lost the network ($names)" } elseif ($names) { "Gateway $names does not answer ping" } else { 'No gateway found' }
    Set-Color $ui.RefPill Background $(if ($up.Count) { 'GoodBg' } elseif ($seen.Count) { 'BadBg' } else { 'Track' })

    # Device pings
    $watched = @($script:Refs) + @($script:Devices)
    foreach ($d in @($script:Devices)) {
        if ($d.Task -and $d.Task.IsCompleted) {
            $ok = $d.Task.Status -eq 'RanToCompletion' -and $d.Task.Result.Status -eq 'Success'
            if ($ok) { $d.LastMs = $d.Task.Result.RoundtripTime }
            $d.Task = $null
            $wasSafe = $d.Phase -eq 'Safe'
            $msg = Update-DeviceState -Device $d -Reply $ok -Now $now -ReferenceUp (Test-ReferenceUp $d $watched $now) -MissesRequired $MissesRequired -SettleSeconds $SettleSeconds
            if ($msg -and $wasSafe) { Hide-SafeNotice }
            if ($msg) {
                Write-Log "$($d.Name) [$($d.IP)]: $msg"
                if ($d.Phase -eq 'Safe') {
                    [Media.SystemSounds]::Asterisk.Play()
                    if (-not @($script:Devices | Where-Object { Test-DeviceBusy $_ }).Count) {
                        Show-Notice "Done. Safe to unplug: $(($script:Devices | Where-Object { $_.Phase -eq 'Safe' } | ForEach-Object Name) -join ', ')" 600 -Good
                    }
                }
            }
            if ($d.Phase -eq 'Rebooting' -and $now - $d.PhaseStart -ge $SlowSeconds) {
                Set-Phase $d 'Failed' $now $(if ($d.WentDown) { "Did not come back within $SlowSeconds s." } else { "No outage seen within $SlowSeconds s. Check if it rebooted." })
                Write-Log "$($d.Name) [$($d.IP)]: $($d.Detail)"
            }
        }
        if (-not $d.Task) { $d.Task = $d.Ping.SendPingAsync($d.IP, 900) }
    }

    # SSH jobs run one at a time, in the order requested
    if ($script:Job -and $script:Job.Handle.IsCompleted) {
        $d = $script:Job.Device
        try { $res = @($script:Job.PS.EndInvoke($script:Job.Handle))[-1] }
        catch { $res = [pscustomobject]@{ Result = 'Failed'; LoggedIn = $false; Message = $_.Exception.Message } }
        if (-not $res) { $res = [pscustomobject]@{ Result = 'Failed'; LoggedIn = $false; Message = 'No result from SSH' } }
        $script:Job.PS.Dispose(); $script:Job = $null
        Save-Login $d $d.Credential $res.LoggedIn $res.Message
        $d.Credential = $null
        if ($res.Message -match 'Permission denied') { $res.Message = "Wrong password for user '$($d.UI.User.Text.Trim())'. Type this device's password and try again." }
        # Only a confirmed power-off may lead to SAFE. An unconfirmed reboot is watched like any other.
        $phase = if ($res.Result -eq 'Failed') { 'Failed' } elseif ($d.Action -eq 'reboot') { 'Rebooting' } elseif ($res.Result -eq 'Confirmed') { 'ShuttingDown' } else { 'Unconfirmed' }
        $d.Misses = 0; $d.WentDown = $false
        Set-Phase $d $phase (Get-MonotonicSeconds) $res.Message
        Write-Log "$($d.Name) [$($d.IP)]: $($res.Message)"
    }
    if (-not $script:Job -and $script:Queue.Count) {
        $d = $script:Queue.Dequeue()
        if (Test-JustReplied $d) {
            Set-Phase $d 'Sending'
            Write-Log "$($d.Name) [$($d.IP)]: connecting over SSH as $($d.Credential.UserName)"
            $script:Job = Start-ShutdownJob $d.IP $d.Credential $d.OS $d.Action
            $script:Job.Device = $d
        }
        else {
            $d.Credential = $null
            Set-Phase $d 'Failed' (Get-MonotonicSeconds) 'It stopped answering ping before the command was sent. Nothing was sent.'
            Write-Log "$($d.Name) [$($d.IP)]: $($d.Detail)"
        }
    }

    Receive-CommandOutput
    Receive-Health

    # Scan results go straight into the list
    if ($script:ScanJob -and $script:ScanJob.Handle.IsCompleted) {
        $job = $script:ScanJob; $script:ScanJob = $null
        $ui.Scan.Content = 'Scan network'; $ui.Scan.IsEnabled = $true
        try { $found = @($job.PS.EndInvoke($job.Handle) | Where-Object { $_.IP -notin $gateways }) } finally { $job.PS.Dispose() }
        $before = $script:Devices.Count
        foreach ($f in ($found | Sort-Object @{ Expression = 'RaspberryPi'; Descending = $true }, @{ Expression = { [version]$_.IP } })) {
            Add-Device -Name (([string]$f.Name) -split '\.')[0] -IP $f.IP -User $(if ($f.RaspberryPi) { 'pi' } else { '' }) -IsPi $f.RaspberryPi -Keep $false
        }
        Save-Devices; Update-UserChoices
        $new = $script:Devices.Count - $before
        Write-Log "Scan finished: $($found.Count) SSH device(s), $new new"
        Show-Notice "Scan finished: $new new device(s) added to the list. Tick the ones you want to power off."
    }

    # Module install
    if ($script:InstallJob -and $script:InstallJob.Handle.IsCompleted) {
        $job = $script:InstallJob; $script:InstallJob = $null
        $err = ''
        try { $null = $job.PS.EndInvoke($job.Handle) } catch { $err = $_.Exception.Message }
        $job.PS.Dispose()
        $ui.Install.IsEnabled = $true
        $script:HaveSsh = [bool](Get-Module -ListAvailable -Name Posh-SSH)
        if ($script:HaveSsh) { Show-Notice 'Posh-SSH installed. Ready.' } else { Show-Notice "Install failed: $err" -OfferInstall }
        Write-Log $ui.NoticeText.Text
    }
    Update-View
}

# ------------------------------------------------------------------ Buttons
function Show-Page { param([string]$Name)
    foreach ($p in 'Devices', 'Commands', 'Log') { $ui["Page$p"].Visibility = if ($p -eq $Name) { 'Visible' } else { 'Collapsed' } }
}
$ui.TabDevices.Add_Checked({ Show-Page 'Devices' })
$ui.TabCommands.Add_Checked({ Show-Page 'Commands' })
$ui.TabLog.Add_Checked({ Show-Page 'Log'; $ui.Log.ScrollToEnd() })
$ui.Theme.Add_Click({ Invoke-Safe { $script:Dark = -not $script:Dark; Set-Theme; Set-Content -Path $ThemeFile -Value $(if ($script:Dark) { 'dark' } else { 'light' }) } })
$ui.Health.Add_Click({ Invoke-Safe { Invoke-HealthClick } })
$ui.Copy.Add_Click({ Invoke-Safe { if ($ui.Out.Text) { [Windows.Clipboard]::SetText($ui.Out.Text); Show-Notice 'Output copied.' 3 -Good } } })
$ui.OpenLog.Add_Click({ Invoke-Safe { Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$DataDir`"" } })
$window.Add_SizeChanged({ $ui.Cards.Columns = if ($window.ActualWidth -lt 1080) { 1 } else { 2 } })
$window.Add_SourceInitialized({ Set-TitleBar })

$ui.ShowAdd.Add_Click({ $ui.AddRow.Visibility = if ($ui.AddRow.Visibility -eq 'Visible') { 'Collapsed' } else { 'Visible' } })

$ui.Add.Add_Click({ Invoke-Safe {
    $ip = $ui.AddIP.Text.Trim(); $name = $ui.AddName.Text.Trim()
    if (-not (Test-IPv4 $ip)) { Show-Notice 'Enter a valid IPv4 address.'; return }
    Add-Device -Name $name -IP $ip -OS $(if ($ui.AddWin.IsChecked) { 'Windows' } else { 'Linux' }) -User $ui.AddUser.Text.Trim() -IsPi $false -Keep $true
    Save-Devices; Update-UserChoices; Update-View
    $ui.AddName.Clear(); $ui.AddIP.Clear(); $ui.AddUser.Clear(); $ui.AddWin.IsChecked = $false
} })

function Invoke-ScanClick {
    $p = ConvertTo-ScanPrefix $ui.Net.Text
    if (-not $p) { Show-Notice 'Enter your network, for example 192.0.2'; return }
    $ui.Net.Text = $p
    $ui.Scan.IsEnabled = $false; $ui.Scan.Content = 'Scanning...'
    Write-Log "Scanning $p.1-254 for SSH devices"
    $script:ScanJob = Start-ScanJob $p
}
$ui.Scan.Add_Click({ Invoke-Safe { Invoke-ScanClick } })
$ui.EmptyScan.Add_Click({ Invoke-Safe { if (-not $script:ScanJob) { Invoke-ScanClick } } })

function Add-MyPis {
    if (-not $StarterDevices.Count) { Show-Notice 'No devices of your own yet. Copy devices.example.json to devices.local.json, fill it in and start the app again.'; return }
    foreach ($s in $StarterDevices) { Add-Device $s.Name $s.IP 'Linux' $s.User $true $true }
    Save-Devices; Update-UserChoices; Update-View
}
$ui.MyPis.Add_Click({ Invoke-Safe { Add-MyPis } })
$ui.EmptyPis.Add_Click({ Invoke-Safe { Add-MyPis } })

$ui.Install.Add_Click({ Invoke-Safe {
    $ui.Install.IsEnabled = $false
    $ui.NoticeText.Text = 'Installing Posh-SSH for your Windows user. This can take a minute...'
    $script:InstallJob = Start-Background {
        $ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        if ($PSVersionTable.PSVersion.Major -lt 6) { $null = Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force }
        Install-Module -Name Posh-SSH -RequiredVersion 4.0.0 -Scope CurrentUser -Force -AllowClobber
    } @()
} })

$ui.PickPis.Add_Click({ Invoke-Safe {
    foreach ($d in $script:Devices) { if ($d.IsPi -and (Test-CanPowerOff $d)) { $d.UI.Tick.IsChecked = $true; $d.Keep = $true } }
    Reset-Armed; Save-Devices; Update-View
} })
$ui.PickNone.Add_Click({ Invoke-Safe { foreach ($d in $script:Devices) { $d.UI.Tick.IsChecked = $false }; Reset-Armed; Update-View } })
$ui.Preset.Add_SelectionChanged({ Invoke-Safe { if ($ui.Preset.SelectedItem) { $ui.Cmd.Text = $Presets[[string]$ui.Preset.SelectedItem] } } })
$ui.Cmd.Add_TextChanged({ $script:RunArmed = $null })
$ui.Cmd.Add_KeyDown({ if ($_.Key -eq 'Return') { Invoke-Safe { Invoke-RunClick } } })
$ui.Run.Add_Click({ Invoke-Safe { Invoke-RunClick } })
$ui.Term.Add_Click({ Invoke-Safe { Invoke-RunClick -Terminal } })
$ui.Bulk.Add_Click({ Invoke-Safe { Invoke-BulkClick } })

$window.Add_Closing({
    if (@($script:Devices | Where-Object { Test-DeviceBusy $_ }).Count -and
        [Windows.MessageBox]::Show("A shutdown is still in progress. If you close now you will not see when it is safe.`n`nClose anyway?", $Title, 'YesNo', 'Warning', 'No') -ne 'Yes') { $_.Cancel = $true; return }
    Invoke-Safe { Save-Devices }
})

# -------------------------------------------------------------- Device list
if (Test-Path $DeviceFile) {
    foreach ($s in @(Import-Csv $DeviceFile)) { if (Test-IPv4 $s.IP) { Add-Device $s.Name $s.IP $s.OS $s.User ($s.IsPi -eq 'True') $true } }
}
else {
    foreach ($s in $StarterDevices) { Add-Device $s.Name $s.IP 'Linux' $s.User $true $true }
    if (Test-Path $OldFile) { foreach ($s in @(Import-Csv $OldFile)) { if (Test-IPv4 $s.IP) { Add-Device $s.Name $s.IP $s.OS $s.User ($s.IsPi -eq 'True') $true } } }
    Save-Devices
}
Update-UserChoices
Set-Theme
Update-View

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [timespan]::FromSeconds(1)
$timer.Add_Tick({ Invoke-Safe { Invoke-Tick } })

Write-Log "Ready. SAFE needs $MissesRequired lost pings + $SettleSeconds s. Log: $LogFile"
if (-not $script:HaveSsh) { Show-Notice 'One-time setup: the Posh-SSH module is needed to log in with a password.' -OfferInstall }
if ($ConfigProblem) { Write-Log "Config: $ConfigProblem"; Show-Notice "Your device file was not used. $ConfigProblem" 60 }
$timer.Start()
$null = $ui.Pass.Focus()
$splash.Close()
$null = $window.ShowDialog()
$timer.Stop()
exit 0
