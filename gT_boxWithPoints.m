function [cBar, cPlot] = gT_boxWithPoints(xInd, cData, cColor, ax, jitterWidth, markerAlpha)
% gT_boxWithPoints - boxchart at xInd with individual data points overlaid
%
% INPUTS
%   xInd        : scalar x-position of the box
%   cData       : vector of data values
%   cColor      : (optional) [1x3] RGB triplet for box face. Default blue.
%   ax          : (optional) axis handle. Default gca.
%   jitterWidth : (optional) half-width of horizontal jitter for points.
%                 Default 0.15. Set 0 to disable jitter.
%   markerAlpha : (optional) scalar in [0 1] for marker face+edge alpha.
%                 Default 1 (opaque). Lower values make points less dominant.
%
% OUTPUTS
%   cBar  : handle to boxchart object
%   cPlot : handle to scatter overlay (individual points)

if ~exist('cColor', 'var') || isempty(cColor)
    cColor = [0 0.4470 0.7410];
end
if ~exist('ax', 'var') || isempty(ax)
    ax = gca;
end
if ~exist('jitterWidth', 'var') || isempty(jitterWidth)
    jitterWidth = 0.15;
end
if ~exist('markerAlpha', 'var') || isempty(markerAlpha)
    markerAlpha = 1;
end

cData = cData(:);
wasHeld = ishold(ax);
hold(ax, 'on');

xData = repmat(xInd, length(cData), 1);
cBar = boxchart(ax, xData, cData);
cBar.BoxFaceColor = cColor;
cBar.BoxFaceAlpha = 0.8;
cBar.LineWidth = 2;
cBar.MarkerStyle = 'none';   % suppress boxchart's own outlier dots; the
                             % scatter overlay below shows every observation.

ok = ~isnan(cData);
nOk = sum(ok);
if nOk > 1 && jitterWidth > 0
    ptJit = (rand(nOk, 1) - 0.5) * jitterWidth * 2;
else
    ptJit = zeros(nOk, 1);
end
cPlot = scatter(ax, xInd + ptJit, cData(ok), 25, ...
    'MarkerFaceColor', 'w', 'MarkerEdgeColor', 'k', ...
    'LineWidth', 2, ...
    'MarkerFaceAlpha', markerAlpha, 'MarkerEdgeAlpha', markerAlpha);

if ~wasHeld, hold(ax, 'off'); end
